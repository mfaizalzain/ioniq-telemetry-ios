@preconcurrency import CarPlay
import Combine
import CorePersistence
import CoreDomain
import CoreRouting
import Foundation
import UIKit

/// Owns the CarPlay template stack and keeps it fed with live data.
///
/// Templates are mutated in place — `CPListItem.setDetailText`, reassigning
/// `CPInformationTemplate.items` — rather than rebuilt and re-pushed. Rebuilding
/// flickers and resets scroll position, which on a screen a driver glances at is
/// worse than showing nothing.
///
/// Refreshes are throttled: telemetry arrives at up to 2 Hz, far faster than
/// anyone can read, and every update is work done in the car's render loop.
@MainActor
final class CarPlayCoordinator {

    /// Slow enough to be readable and cheap, fast enough to feel live.
    private static let refreshInterval: TimeInterval = 2
    /// How often the range guard looks at the destination, independent of the
    /// 2 s telemetry refresh — the alert is the rare event, not the frame rate.
    private static let rangeCheckInterval: TimeInterval = 2 * 60
    /// One alert per destination, then this cooldown before the same destination
    /// can raise another. The driver has seen it; repeating it adds noise.
    private static let rangeAlertCooldown: TimeInterval = 5 * 60

    private let interfaceController: CPInterfaceController
    private let services: AppServices

    private let statusTemplate = CPInformationTemplate(
        title: String(localized: "Vehicle"),
        layout: .twoColumn,
        items: [],
        actions: []
    )
    private let chargingTemplate = CPInformationTemplate(
        title: String(localized: "Charging"),
        layout: .twoColumn,
        items: [],
        actions: []
    )
    private let chargersTemplate = CPPointOfInterestTemplate(
        title: String(localized: "Chargers"),
        pointsOfInterest: [],
        selectedIndex: NSNotFound
    )
    private let tripsTemplate = CPListTemplate(title: String(localized: "Trips"), sections: [])
    private let planTemplate = CPListTemplate(title: String(localized: "My Plan"), sections: [])

    private var telemetry = VehicleTelemetry()
    private var connectionState: ObdConnectionState = .disconnected
    private var lastRefresh = Date.distantPast
    private var cancellables = Set<AnyCancellable>()

    /// Learned consumption from recent trip history, or nil when insufficient data.
    /// Mirrors Android Auto's learnedConsumptionKwhPer100Km in ChargerReach.kt.
    private var learnedConsumption: Float?
    private var lastLearnedConsumptionAt = Date.distantPast
    private static let learnedConsumptionRefreshInterval: TimeInterval = 5 * 60

    /// In-flight async tasks tracked so `stop()` and `setPoiDestination(_:)` can cancel them.
    private var nearbyRefreshTask: Task<Void, Never>?
    private var rangeCheckTask: Task<Void, Never>?
    private var poiPoolTask: Task<Void, Never>?
    private var occupancyTask: Task<Void, Never>?

    /// Last batch of fetched chargers, so we can re-rank on telemetry updates
    /// without re-fetching from the API.
    private var fetchedChargers: [Charger] = []
    /// Live occupancy per charger id, fetched once per area load.
    private var lastLiveStatus: [String: CarPlayPointOfInterest.ChargerLiveStatus]?
    private var lastOrigin: LatLon?

    /// Latest active trip plan, so the plan tab can be rebuilt from the
    /// subscription without re-subscribing.
    private var lastPlan: TripPlan?

    /// True once the initial charger fetch has populated the map at least once.
    /// Range alerts before that would be judging against an empty candidate
    /// pool and could cry wolf.
    private var chargersLoaded = false

    /// First plan stop's charger id that already got a "may be full" alert.
    /// Guards against re-alerting on every poll cycle.
    private var lastAlertedStopId: String?

    /// Sparse occupancy poller — Places bills per request against the user's key.
    private var occupancyTimer: Timer?
    /// Nearby chargers and their live status are refreshed periodically while
    /// CarPlay stays connected. The list is also re-centered after the car has
    /// moved far enough that the original search area is no longer "nearby".
    private var nearbyRefreshTimer: Timer?
    private var nearbyRefreshInFlight = false
    private static let nearbyRefreshInterval: TimeInterval = 4 * 60
    private static let nearbyMoveRefreshDistanceKm = 5.0

    /// Rolling live consumption measured from OBD power and speed.
    private let consumptionEstimator = LiveConsumptionEstimator()
    /// Predicts arrival SOC from live behavior rescaled over the plan's
    /// per-leg elevation — the ABRP-style "model the road, calibrate to the
    /// driver" estimate. Rebuilt on demand so a calibration change made on the
    /// phone shows up here without a reconnect.
    private var arrivalEstimator: LiveArrivalEstimator {
        LiveArrivalEstimator(consumption: ConsumptionModel(
            calibration: CalibrationFactors(snapshot: services.userPreferences.calibration)
        ))
    }
    /// Decides whether the next destination is reachable, and which charger best
    /// extends range when it is not.
    private let rangeAdvisor = DestinationRangeAdvisor()
    private var rangeCheckTimer: Timer?
    /// Destination chosen from a charger pin. The plan's own destination takes
    /// precedence while a plan is active.
    private var poiDestination: LatLon?
    private var poiDestinationName: String?
    /// Chargers around the chosen destination, fetched once per destination so
    /// the suggestion pool covers the far end of the trip without re-billing.
    private var destinationPool: [Charger] = []
    /// In-memory cache of far-end pools keyed by rounded destination
    /// coordinate. Tapping the same charger twice reuses the pool instead of
    /// re-billing the charger API (Google Places users pay per request).
    private var destinationPoolCache: [String: [Charger]] = [:]
    /// Guards against overlapping async range checks.
    private var rangeCheckInFlight = false
    private var lastRangeAlertKey: String?
    private var lastRangeAlertAt = Date.distantPast
    /// The plan list's live-arrival row, updated in place on the telemetry tick
    /// (rebuilding the whole list every 2 s would flicker).
    private var lastPlanLiveItem: CPListItem?
    /// The plan list's destination row, updated with the remaining route
    /// distance as the driver's fresh location changes.
    private var lastPlanDestinationItem: CPListItem?
    /// Cached so the status screen and the plan row agree within a tick.
    private var lastArrivalEstimate: LiveArrival?

    init(interfaceController: CPInterfaceController, services: AppServices) {
        self.interfaceController = interfaceController
        self.services = services
    }

    // MARK: - Lifecycle

    func start() {
        statusTemplate.tabTitle = String(localized: "Vehicle")
        statusTemplate.tabImage = UIImage(systemName: "car.fill")
        chargingTemplate.tabTitle = String(localized: "Charging")
        chargingTemplate.tabImage = UIImage(systemName: "bolt.fill")
        chargersTemplate.tabTitle = String(localized: "Chargers")
        chargersTemplate.tabImage = UIImage(systemName: "ev.charger.fill") ?? UIImage(systemName: "bolt.car.fill")
        planTemplate.tabTitle = String(localized: "Plan")
        planTemplate.tabImage = UIImage(systemName: "map.fill")
        tripsTemplate.tabTitle = String(localized: "Trips")
        tripsTemplate.tabImage = UIImage(systemName: "list.bullet")

        // CarPlay's carplay-charging entitlement caps the tab bar at 4 tabs; respect
        // the runtime maximum and include charging details in the Vehicle tab when
        // the Charging tab would overflow.
        let maxTabs = CarPlayLimits.usableLimit(CPTabBarTemplate.maximumTabCount, fallback: 4)
        let preferredTabs: [CPTemplate] = maxTabs >= 5
            ? [statusTemplate, chargingTemplate, chargersTemplate, planTemplate, tripsTemplate]
            : [statusTemplate, chargersTemplate, planTemplate, tripsTemplate]
        let tabBar = CPTabBarTemplate(templates: CarPlayLimits.clamp(preferredTabs, to: maxTabs))
        interfaceController.setRootTemplate(tabBar, animated: true, completion: nil)

        refreshLearnedConsumption(force: true)
        refreshStatus()
        refreshCharging()
        reloadTrips()

        services.telemetry.state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.onTelemetry($0) }
            .store(in: &cancellables)

        services.telemetry.connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self else { return }
                self.connectionState = state
                self.refreshStatus()
            }
            .store(in: &cancellables)

        services.activePlan.activePlan
            .receive(on: DispatchQueue.main)
            .sink { [weak self] plan in
                guard let self else { return }
                self.lastPlan = plan
                // A cleared plan means a fresh journey; the next plan may reuse
                // the same charger, and it deserves its own alert.
                if plan == nil { self.lastAlertedStopId = nil }
                self.reloadPlan()
                // A new plan moves the destination; look at it immediately rather
                // than waiting out the range timer.
                self.scheduleRangeCheck()
            }
            .store(in: &cancellables)

        startOccupancyTimer()
        startNearbyRefreshTimer()
        startRangeTimer()

        refreshNearbyData()
    }

    /// Called after `AppServices.initialize()` completes so preferences and
    /// entitlements loaded asynchronously are immediately reflected.
    func refreshAfterInitialize() {
        refreshLearnedConsumption(force: true)
        refreshStatus()
        refreshCharging()
        reloadTrips()
        reloadPlan()
    }

    func stop() {
        cancellables.removeAll()
        occupancyTimer?.invalidate()
        occupancyTimer = nil
        nearbyRefreshTimer?.invalidate()
        nearbyRefreshTimer = nil
        rangeCheckTimer?.invalidate()
        rangeCheckTimer = nil
        nearbyRefreshTask?.cancel()
        nearbyRefreshTask = nil
        nearbyRefreshInFlight = false
        rangeCheckTask?.cancel()
        rangeCheckTask = nil
        rangeCheckInFlight = false
        poiPoolTask?.cancel()
        poiPoolTask = nil
        occupancyTask?.cancel()
        occupancyTask = nil
    }

    private func onTelemetry(_ sample: VehicleTelemetry) {
        telemetry = sample
        // Feed the live consumption estimate on every frame — it is an EMA, so
        // the cost is trivial and a 2 s throttle would just blur the window.
        consumptionEstimator.update(sample)
        let now = Date()
        guard now.timeIntervalSince(lastRefresh) >= Self.refreshInterval else { return }
        lastRefresh = now
        refreshStatus()
        refreshCharging()
        refreshChargers()
        refreshLiveOverlay()
        refreshNearbyIfCarMoved()
    }

    // MARK: - Status

    private func refreshLearnedConsumption(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastLearnedConsumptionAt) >= Self.learnedConsumptionRefreshInterval else {
            return
        }
        lastLearnedConsumptionAt = now
        let cutoff = now.addingTimeInterval(-learnedConsumptionWindow)
        learnedConsumption = (try? services.tripLog.trips(since: cutoff)).flatMap { trips in
            learnedConsumptionKwhPer100Km(trips: trips)
        }
    }

    private func refreshStatus() {
        refreshLearnedConsumption()

        let soc = telemetry.socDisplay ?? telemetry.socBms
        let usableKwh = Ioniq5RoutingConstants.usableKwhForProfile(
            services.userPreferences.activeProfileId,
            customKwh: services.userPreferences.customUsableBatteryKwh
        )
        var items: [CPInformationItem] = [
            CPInformationItem(title: String(localized: "Charge"), detail: soc.map { String(format: "%.0f%%", $0) } ?? "—"),
            CPInformationItem(title: String(localized: "Range"), detail: estimatedRangeText),
            CPInformationItem(title: String(localized: "Power"), detail: format(telemetry.powerKw, "kW", decimals: 1)),
            CPInformationItem(title: String(localized: "Battery health"), detail: format(telemetry.soh, "%", decimals: 0)),
            CPInformationItem(title: String(localized: "Pack temp"), detail: packTempText),
            CPInformationItem(title: String(localized: "Adapter"), detail: ConnectionLabel.text(for: connectionState))
        ]
        if telemetry.isCharging {
            let power = telemetry.powerKw.map { abs($0) }
            let to80 = CarPlayMetrics.chargeTimeLabel(
                socPercent: soc,
                powerKw: power,
                usableKwh: usableKwh,
                isCharging: true,
                targetSocPercent: 80,
                reachedLabel: String(localized: "Reached")
            )
            items.append(CPInformationItem(
                title: String(localized: "To 80%"),
                detail: to80 == CarPlayMetrics.chargeTimeUnknown ? "—" : to80
            ))
        }
        if let live = consumptionEstimator.kwhPer100Km {
            items.append(CPInformationItem(
                title: String(localized: "Live use"),
                detail: CarPlayMetrics.formatConsumption(
                    kwhPer100Km: Double(live),
                    unitSystem: services.userPreferences.unitSystem
                )
            ))
        }
        if let arrival = lastArrivalEstimate?.destination {
            var detail = String(format: String(localized: "~%.0f%%"), arrival.predictedArrivalSocPercent)
            if let planned = lastArrivalEstimate?.destinationPlannedSoc {
                detail += String(format: String(localized: " (plan %.0f%%)"), planned)
            }
            items.append(CPInformationItem(title: String(localized: "Arrive"), detail: detail))
        }
        if let lock = telemetry.bodyLockState {
            let lockDetail: String = {
                if lock.hoodOpen == true { return String(localized: "Hood open") }
                if lock.anyDoorOrHoodOpen { return String(localized: "Door open") }
                if lock.allDoorsLocked == true { return String(localized: "Locked") }
                if lock.allDoorsLocked == false { return String(localized: "Unlocked") }
                return "—"
            }()
            let lockItem = CPInformationItem(title: String(localized: "Doors"), detail: lockDetail)
            if lock.anyDoorOrHoodOpen {
                // Promote open door/hood right after Charge so the driver spots it immediately.
                items.insert(lockItem, at: min(1, items.count))
            } else {
                items.append(lockItem)
            }
        }
        if let low = lowTyres, !low.isEmpty {
            items.append(CPInformationItem(title: String(localized: "Low tyre"), detail: low))
        }
        // Reassigning `items` updates in place; pushing a new template would not.
        // `CPInformationTemplate` keeps the first 10 items and drops the rest
        // silently, so clamp here rather than discovering a missing row on a head
        // unit: the oldest optional rows ("Arrive", "Low tyre") go last and the
        // core battery readings are never the ones dropped.
        statusTemplate.items = CarPlayLimits.clamp(items, to: CarPlayLimits.informationItemLimit)
    }

    private var estimatedRangeText: String {
        let unitSystem = services.userPreferences.unitSystem
        guard let soc = telemetry.socDisplay ?? telemetry.socBms else {
            return CarPlayMetrics.formatDistance(km: .nan, unitSystem: unitSystem, decimals: 0)
        }
        let usableKwh = Ioniq5RoutingConstants.usableKwhForProfile(
            services.userPreferences.activeProfileId,
            customKwh: services.userPreferences.customUsableBatteryKwh
        )
        // Android Auto multi-step range calculation (ChargerReach.kt):
        //   1. Learn from trip history if enough data exists
        //   2. Adjust baseline for HVAC in extreme temperatures
        //   3. range = soc% × usableKwh / effectiveConsumption × 100
        //
        // `usableKwh` of 0 is "no profile", not a pack, so the helper returns nil
        // rather than the ±Infinity this used to render as a range.
        let ambientTempC = telemetry.ambientTempC
        let consumption = effectiveConsumptionKwhPer100Km(ambientTempC: ambientTempC, learned: learnedConsumption)
        let km = CarPlayMetrics.estimatedRangeKm(
            socPercent: soc,
            usableKwh: usableKwh,
            consumptionKwhPer100Km: Double(consumption)
        )
        return CarPlayMetrics.formatDistance(km: km ?? .nan, unitSystem: unitSystem, decimals: 0)
    }

    private var packTempText: String {
        guard !telemetry.moduleTempsC.isEmpty else { return "—" }
        let avgC = Double(telemetry.moduleTempsC.reduce(0, +)) / Double(telemetry.moduleTempsC.count)
        if services.userPreferences.unitSystem == .imperial {
            let f = Int((avgC * 9 / 5 + 32).rounded())
            return "\(f)°F"
        }
        return "\(Int(avgC.rounded()))°C"
    }

    private var lowTyres: String? {
        guard let tires = telemetry.tirePressuresKpa else { return nil }
        let low = [
            (String(localized: "FL"), tires.fl),
            (String(localized: "FR"), tires.fr),
            (String(localized: "RL"), tires.rl),
            (String(localized: "RR"), tires.rr)
        ]
            .filter { $0.1 < 220 }
        guard !low.isEmpty else { return nil }
        let isImperial = services.userPreferences.unitSystem == .imperial
        return low.map { wheel, kpa in
            if isImperial {
                let psi = Int((Double(kpa) * 0.145038).rounded())
                return String(format: String(localized: "%@ %d PSI"), wheel, psi)
            }
            return String(format: String(localized: "%@ %d kPa"), wheel, Int(kpa.rounded()))
        }.joined(separator: ", ")
    }

    // MARK: - Charging

    private func refreshCharging() {
        let usableKwh = Ioniq5RoutingConstants.usableKwhForProfile(
            services.userPreferences.activeProfileId,
            customKwh: services.userPreferences.customUsableBatteryKwh
        )
        guard telemetry.isCharging else {
            chargingTemplate.items = [
                CPInformationItem(title: String(localized: "Status"), detail: String(localized: "Not charging"))
            ]
            return
        }

        let soc = telemetry.socDisplay ?? telemetry.socBms
        let power = telemetry.powerKw.map { abs($0) }
        var items = [
            CPInformationItem(title: "Status", detail: telemetry.chargeType?.rawValue ?? String(localized: "Charging")),
            CPInformationItem(title: String(localized: "Charge"), detail: soc.map { String(format: "%.0f%%", $0) } ?? "—"),
            CPInformationItem(title: String(localized: "Power"), detail: format(power, "kW", decimals: 1))
        ]
        // Three distinct outcomes, not "row missing": a forecast, an honest "--",
        // and the reached label. The Android screen collapsed every failure —
        // unplugged, SOC null, power ≤ 1 kW — into "Reached"/"Full", so a parked
        // car with no OBD reading claimed to be fully charged.
        for (target, reached) in [(Float(80), String(localized: "Reached")), (Float(100), String(localized: "Full"))] {
            let label = CarPlayMetrics.chargeTimeLabel(
                socPercent: soc,
                powerKw: power,
                usableKwh: usableKwh,
                isCharging: true,
                targetSocPercent: target,
                reachedLabel: reached
            )
            items.append(CPInformationItem(
                title: String(format: String(localized: "To %d%%"), Int(target)),
                detail: label == CarPlayMetrics.chargeTimeUnknown ? "—" : label
            ))
        }
        if let aux = telemetry.auxVoltage {
            items.append(CPInformationItem(
                title: String(localized: "12 V Aux"),
                detail: String(format: "%.1f V", aux)
            ))
        }
        if let cec = telemetry.cumulativeEnergyChargedKwh {
            items.append(CPInformationItem(
                title: String(localized: "Lifetime charged"),
                detail: String(format: "%.0f kWh", cec)
            ))
        }
        chargingTemplate.items = CarPlayLimits.clamp(items, to: CarPlayLimits.informationItemLimit)
    }

    // MARK: - Chargers

    private func loadChargers(center: LatLon) async {
        guard let chargers = try? await services.chargers.chargersForInCar(center: center) else {
            return
        }

        let liveStatus = await loadLiveStatus(for: chargers, center: center)
        fetchedChargers = chargers
        lastLiveStatus = liveStatus
        lastOrigin = center
        renderChargers(at: center)
        // The candidate pool exists now — don't wait out the range timer for
        // the first meaningful check.
        chargersLoaded = true
        scheduleRangeCheck()
    }

    /// Gets a current fix before every nearby refresh. If the car is still in the
    /// same search area, only occupancy is refreshed; moving to a new area fetches
    /// a new charger set and status snapshot around the new position.
    private func refreshNearbyData() {
        guard !nearbyRefreshInFlight else { return }
        nearbyRefreshInFlight = true
        nearbyRefreshTask?.cancel()
        nearbyRefreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.nearbyRefreshInFlight = false }
            guard let center = await CarPlayLocation.shared.currentLocation(), !Task.isCancelled else { return }

            let moved = self.lastOrigin.map {
                approxDistanceKm($0, center) >= Self.nearbyMoveRefreshDistanceKm
            } ?? true
            if moved || self.fetchedChargers.isEmpty {
                await self.loadChargers(center: center)
                return
            }

            // Keep the distance labels and SOC-aware ordering based on the
            // driver's current position even when the charger search area is
            // reused. The status request is still centered on this fresh fix.
            self.lastOrigin = center
            let liveStatus = await self.loadLiveStatus(
                for: self.fetchedChargers,
                center: center
            )
            guard !Task.isCancelled else { return }
            self.lastLiveStatus = liveStatus
            self.renderChargers(at: center)
        }
    }

    private func refreshNearbyIfCarMoved() {
        guard let current = CarPlayLocation.shared.freshFix,
              let origin = lastOrigin,
              approxDistanceKm(origin, current) >= Self.nearbyMoveRefreshDistanceKm else { return }
        refreshNearbyData()
    }

    private func startNearbyRefreshTimer() {
        nearbyRefreshTimer = Timer.scheduledTimer(
            withTimeInterval: Self.nearbyRefreshInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.refreshNearbyData() }
        }
    }

    /// Live occupancy for the listed chargers, when the requirements are met
    /// (Pro + Google key) — the same gate as the phone's Nearby Chargers list.
    /// One Places request for the whole area, matched to each charger's
    /// physical site via `ChargerStationMatching`. Returns nil when the
    /// requirements aren't met or the lookup failed — rows then carry no
    /// status, never a guess.
    private func loadLiveStatus(
        for chargers: [Charger],
        center: LatLon
    ) async -> [String: CarPlayPointOfInterest.ChargerLiveStatus]? {
        guard services.isPro,
              services.userPreferences.chargerOccupancyAlerts,
              let key = services.userPreferences.googleMapsApiKey,
              !key.isEmpty else { return nil }
        guard let statuses = try? await services.occupancy.matchedStatuses(
            for: chargers,
            center: center,
            radiusM: ChargerRepository.inCarRadiusKm * 1_000,
            apiKey: key
        ) else { return nil }

        var status: [String: CarPlayPointOfInterest.ChargerLiveStatus] = [:]
        for charger in chargers {
            guard let matched = statuses[charger.id] else { continue }
            status[charger.id] = CarPlayPointOfInterest.ChargerLiveStatus(
                available: matched.availableCount,
                total: matched.totalCount
            )
        }
        return status
    }

    /// Re-rank cached chargers with fresh telemetry data — no API fetch needed.
    private func refreshChargers() {
        guard let origin = lastOrigin, !fetchedChargers.isEmpty else { return }
        renderChargers(at: origin)
    }

    private func renderChargers(at origin: LatLon) {
        guard !fetchedChargers.isEmpty else { return }
        let soc = telemetry.socDisplay ?? telemetry.socBms
        let usableKwh = Ioniq5RoutingConstants.usableKwhForProfile(
            services.userPreferences.activeProfileId,
            customKwh: services.userPreferences.customUsableBatteryKwh
        )
        let candidates = rankChargers(
            chargers: fetchedChargers,
            origin: origin,
            socPercent: soc,
            usableKwh: Float(usableKwh),
            ambientTempC: telemetry.ambientTempC,
            learnedKwhPer100Km: learnedConsumption,
            liveKwhPer100Km: consumptionEstimator.kwhPer100Km
        )
        // CarPlay caps a POI template at 12 entries; sending more is dropped
        // silently, so trim to the nearest within comfort/tight bounds first.
        let visible = CarPlayLimits.clamp(candidates, to: CarPlayLimits.pointOfInterestLimit)
        let unitSystem = services.userPreferences.unitSystem
        chargersTemplate.setPointsOfInterest(
            visible.map {
                CarPlayPointOfInterest.make(
                    from: $0,
                    origin: origin,
                    unitSystem: unitSystem,
                    liveStatus: lastLiveStatus?[$0.charger.id],
                    onSetDestination: { [weak self] charger in
                        self?.setPoiDestination(charger)
                    }
                )
            },
            selectedIndex: NSNotFound
        )
    }

    // MARK: - Trips

    private func reloadTrips() {
        let unitSystem = services.userPreferences.unitSystem
        let maxItems = CarPlayLimits.usableLimit(CPListTemplate.maximumItemCount, fallback: 12)
        let trips = (try? services.tripLog.trips(limit: maxItems)) ?? []
        let items = CarPlayLimits.clamp(trips, to: maxItems).map { trip -> CPListItem in
            let item = CPListItem(
                text: trip.startTime.formatted(date: .abbreviated, time: .shortened),
                detailText: String(
                    format: String(localized: "%@ · %.1f kWh"),
                    CarPlayMetrics.formatDistance(km: Double(trip.distanceKm), unitSystem: unitSystem),
                    trip.energyUsedKwh
                )
            )
            // No handler: a trip detail screen would be attention-heavy, and there
            // is nothing actionable on it while driving.
            item.isEnabled = false
            return item
        }
        tripsTemplate.updateSections([
            CPListSection(items: items.isEmpty ? [CPListItem(text: String(localized: "No trips yet"), detailText: nil)] : items)
        ])
    }

    // MARK: - Plan

    private func reloadPlan() {
        let unitSystem = services.userPreferences.unitSystem
        guard let plan = lastPlan else {
            lastPlanLiveItem = nil
            lastPlanDestinationItem = nil
            lastArrivalEstimate = nil
            let placeholder = CPListItem(text: String(localized: "Plan a trip on your phone"), detailText: nil)
            placeholder.isEnabled = false
            planTemplate.updateSections([CPListSection(items: [placeholder])])
            return
        }

        let maxItems = CarPlayLimits.usableLimit(CPListTemplate.maximumItemCount, fallback: 12)

        // Live arrival — the estimate refreshes in place on the telemetry tick;
        // the "—" placeholder is replaced as soon as SOC, position and a
        // consumption figure all exist.
        let liveItem = CPListItem(text: String(localized: "Live arrival"), detailText: "—")
        liveItem.isEnabled = false
        lastPlanLiveItem = liveItem

        let destination = CPListItem(
            text: String(localized: "Destination"),
            detailText: remainingDistanceText(for: plan)
        )
        destination.isEnabled = false
        lastPlanDestinationItem = destination

        // Reserve slots for Live arrival and Destination so the Destination row is
        // never silently dropped by CarPlay's list item cap.
        var items: [CPListItem] = maxItems >= 2 ? [liveItem] : []
        let maxStops = max(maxItems - 2, 0)
        for (index, stop) in plan.stops.prefix(maxStops).enumerated() {
            let item = CPListItem(
                text: "\(index + 1). \(stop.charger.name)",
                detailText: String(
                    format: String(localized: "%@ · arrive %.0f%% · charge %d min · depart %.0f%%"),
                    CarPlayMetrics.formatDistance(km: Double(stop.distanceFromOriginKm), unitSystem: unitSystem),
                    stop.arrivalSoc,
                    stop.chargeMinutes,
                    stop.departureSoc
                )
            )
            // Same as trips: nothing actionable while driving.
            item.isEnabled = false
            items.append(item)
        }
        items.append(destination)

        planTemplate.updateSections([CPListSection(items: items)])
        refreshLiveOverlay()
    }

    // MARK: - Live range guard

    /// A destination the range guard is watching, with the road distance to it
    /// from the driver's current position.
    private struct NextDestination {
        let name: String
        let location: LatLon
        let distanceKm: Float
        /// True when this is the plan's next charging stop, not the final
        /// destination — the live estimate must slice legs to the stop.
        let isStop: Bool
    }

    /// Elevation- and behavior-aware arrival estimates for the road ahead.
    private struct LiveArrival {
        let nextStop: ArrivalEstimate?
        let destination: ArrivalEstimate?
        let nextStopName: String?
        let nextStopPlannedSoc: Float?
        let destinationPlannedSoc: Float?
        let destinationName: String
    }

    private func startRangeTimer() {
        rangeCheckTimer = Timer.scheduledTimer(
            withTimeInterval: Self.rangeCheckInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleRangeCheck()
            }
        }
    }

    /// Sets a charger pin as the range-guard destination. The plan's own
    /// destination takes precedence while a plan is active.
    @MainActor
    func setPoiDestination(_ charger: Charger) {
        let dest = LatLon(lat: charger.lat, lon: charger.lon)
        poiDestination = dest
        poiDestinationName = charger.name
        lastRangeAlertKey = nil
        lastRangeAlertAt = .distantPast
        // Judge with the near pool immediately; the far-end pool (cached or
        // freshly fetched) triggers a second, better-informed check.
        scheduleRangeCheck()
        poiPoolTask?.cancel()
        poiPoolTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let key = String(format: "%.3f,%.3f", dest.lat, dest.lon)
            if let cached = self.destinationPoolCache[key] {
                guard !Task.isCancelled, self.poiDestination == dest else { return }
                self.destinationPool = cached
                self.scheduleRangeCheck()
                return
            }
            // Fetch the far end once, so the suggestion pool covers chargers
            // between here and there, not just the 25 km ring already loaded.
            let pool = (try? await self.services.chargers.chargersNear(center: dest, radiusKm: 35)) ?? []
            guard !Task.isCancelled, self.poiDestination == dest else { return }
            self.destinationPoolCache[key] = pool
            self.destinationPool = pool
            self.scheduleRangeCheck()
        }
    }

    /// Fires the range check, never overlapping a check already in flight.
    private func scheduleRangeCheck() {
        guard !rangeCheckInFlight else { return }
        rangeCheckInFlight = true
        rangeCheckTask?.cancel()
        rangeCheckTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.rangeCheckInFlight = false }
            await self.checkRange()
        }
    }

    private func checkRange() async {
        guard let soc = telemetry.socDisplay ?? telemetry.socBms else { return }
        guard let consumption = currentConsumption else { return }
        guard let position = await CarPlayLocation.shared.currentLocation() else { return }
        guard let next = resolveNextDestination(position: position) else { return }
        guard let arrival = liveArrivalEstimate() else { return }
        // No charger data yet — the candidate pool would be empty and any
        // alert a lie. The initial load schedules its own check once it lands.
        guard chargersLoaded else { return }

        let usableKwh = Ioniq5RoutingConstants.usableKwhForProfile(
            services.userPreferences.activeProfileId,
            customKwh: services.userPreferences.customUsableBatteryKwh
        )

        // Elevation- and behavior-aware prediction for the road ahead. The
        // advisor's flat math still ranks charger candidates below, but the
        // headline number must reflect the climb ahead, not a flat average.
        let predictedArrival: Float
        if next.isStop, let stopEstimate = arrival.nextStop {
            predictedArrival = stopEstimate.predictedArrivalSocPercent
        } else if let destEstimate = arrival.destination {
            predictedArrival = destEstimate.predictedArrivalSocPercent
        } else {
            guard let fallbackArrival = CarPlayMetrics.arrivalSocPercent(
                socPercent: soc,
                driveKm: Double(next.distanceKm),
                usableKwh: usableKwh,
                consumptionKwhPer100Km: Double(consumption)
            ) else { return }
            predictedArrival = fallbackArrival
        }
        guard predictedArrival < services.userPreferences.targetArrivalSocPercent else { return }

        // Candidate pool: the 25 km ring already fetched, chargers around the
        // destination, and the plan's own stops — deduplicated by id.
        var seen = Set<String>()
        var pool: [Charger] = []
        for charger in fetchedChargers + destinationPool + (lastPlan?.stops.map(\.charger) ?? []) {
            guard seen.insert(charger.id).inserted else { continue }
            pool.append(charger)
        }

        let candidates = pool
            .filter { !$0.isRestricted && $0.isOperational }
            .map { charger in
                RouteChargerCandidate(
                    charger: charger,
                    driveKm: roadDistanceKm(position, LatLon(lat: charger.lat, lon: charger.lon))
                )
            }

        // A charger that reported being full is not preferred, but it is not
        // removed either — occupancy changes, and the tie-break only demotes it.
        let availableIds = Set((lastLiveStatus ?? [:]).compactMap { key, status in
            status.isFull ? nil : key
        })

        let advice = rangeAdvisor.advise(
            currentSocPercent: soc,
            usableKwh: usableKwh,
            consumptionKwhPer100Km: Double(consumption),
            distanceToDestinationKm: Double(next.distanceKm),
            reserveSocPercent: services.userPreferences.targetArrivalSocPercent,
            packTempC: packTempC,
            availableChargerIds: availableIds,
            predictedArrivalSocPercent: predictedArrival,
            chargers: candidates
        )

        // One alert per destination, then a cooldown: the driver has seen it.
        let key = "\(next.name)|\(next.location.lat),\(next.location.lon)"
        if lastRangeAlertKey == key,
           Date().timeIntervalSince(lastRangeAlertAt) < Self.rangeAlertCooldown {
            return
        }
        lastRangeAlertKey = key
        lastRangeAlertAt = Date()

        await presentRangeAlert(
            advice: advice,
            destination: next,
            predictedArrivalSocPercent: predictedArrival
        )
    }

    /// The next destination on the active plan (first stop not yet passed, else
    /// the final destination), or the driver's chosen charger pin. Distance is
    /// route distance when a plan is active, road-scaled straight line otherwise.
    private func resolveNextDestination(position: LatLon) -> NextDestination? {
        if let plan = lastPlan {
            let routePoints = services.activePlan.currentRoutePoints
            if !routePoints.isEmpty {
                let (alongKm, _) = RouteGeo.projectOntoRoute(
                    points: routePoints,
                    lat: position.lat,
                    lon: position.lon,
                    totalKm: plan.totalDistanceKm
                )
                if let stop = plan.stops.first(where: { $0.distanceFromOriginKm > alongKm }) {
                    return NextDestination(
                        name: stop.charger.name,
                        location: LatLon(lat: stop.charger.lat, lon: stop.charger.lon),
                        distanceKm: stop.distanceFromOriginKm - alongKm,
                        isStop: true
                    )
                }
                return NextDestination(
                    name: String(localized: "Destination"),
                    location: plan.destination,
                    distanceKm: max(plan.totalDistanceKm - alongKm, 0),
                    isStop: false
                )
            }
        }
        guard let dest = poiDestination else { return nil }
        return NextDestination(
            name: poiDestinationName ?? String(localized: "Destination"),
            location: dest,
            distanceKm: Float(roadDistanceKm(position, dest)),
            isStop: false
        )
    }

    private func presentRangeAlert(
        advice: RangeAdvice,
        destination: NextDestination,
        predictedArrivalSocPercent: Float
    ) async {
        guard !Task.isCancelled else { return }
        let arrival = Int(predictedArrivalSocPercent.rounded())
        let label = destination.name
        let titleVariants: [String]
        var navigateAction: CPAlertAction?

        // CPAlertTemplate displays a SINGLE string chosen from titleVariants
        // (longest that fits the head unit), so each variant must be a complete
        // message ordered longest-to-shortest.
        if let stop = advice.suggestedStop {
            let chargerName = stop.charger.name
            if stop.reachesDestination {
                titleVariants = [
                    String(
                        format: String(localized: "%@ out of reach (~%d%%). Charge %d min at %@ (arrive ~%d%%, dest %d%%)."),
                        label,
                        arrival,
                        stop.chargeMinutes,
                        chargerName,
                        Int(stop.arriveSocPercent),
                        Int(stop.arriveDestinationSocPercent)
                    ),
                    String(
                        format: String(localized: "%@ out of reach (~%d%%). Charge %d min at %@."),
                        label,
                        arrival,
                        stop.chargeMinutes,
                        chargerName
                    ),
                    String(
                        format: String(localized: "Charge at %@ (%d min)"),
                        chargerName,
                        stop.chargeMinutes
                    )
                ]
            } else {
                titleVariants = [
                    String(
                        format: String(localized: "%@ out of reach (~%d%%). Even after %@ you'd arrive at %d%%. Consider another stop."),
                        label,
                        arrival,
                        chargerName,
                        Int(stop.arriveDestinationSocPercent)
                    ),
                    String(
                        format: String(localized: "%@ out of reach (~%d%%). Stop at %@ first."),
                        label,
                        arrival,
                        chargerName
                    ),
                    String(localized: "Low range — charge sooner")
                ]
            }
            let charger = stop.charger
            navigateAction = CPAlertAction(title: String(localized: "Navigate"), style: .default, handler: { [weak self] _ in
                self?.interfaceController.dismissTemplate(animated: true, completion: nil)
                Task { @MainActor in
                    MapsNavigation.navigate(
                        to: LatLon(lat: charger.lat, lon: charger.lon),
                        name: charger.name,
                        preferGoogleMaps: false
                    )
                }
            })
        } else {
            titleVariants = [
                String(
                    format: String(localized: "%@ is out of reach (~%d%%). Nothing nearby can extend your range — charge sooner."),
                    label,
                    arrival
                ),
                String(
                    format: String(localized: "%@ out of reach (~%d%%). Charge sooner."),
                    label,
                    arrival
                ),
                String(localized: "Low range — charge sooner")
            ]
        }

        var actions = navigateAction.map { [$0] } ?? []
        actions.append(CPAlertAction(title: String(localized: "OK"), style: .cancel, handler: { [weak self] _ in
            self?.interfaceController.dismissTemplate(animated: true, completion: nil)
        }))

        let alert = CPAlertTemplate(titleVariants: titleVariants, actions: actions)
        await presentAlert(alert)
    }

    private func presentAlert(_ alert: CPAlertTemplate) async {
        guard !Task.isCancelled else { return }
        if interfaceController.presentedTemplate != nil {
            _ = try? await interfaceController.dismissTemplate(animated: false)
        }
        guard !Task.isCancelled else { return }
        _ = try? await interfaceController.presentTemplate(alert, animated: true)
    }

    /// Road distance between two points — straight line scaled by the same
    /// detour factor the charger ranking uses.
    private func roadDistanceKm(_ from: LatLon, _ to: LatLon) -> Double {
        approxDistanceKm(from, to) * Double(roadDetourFactor)
    }

    /// Consumption to predict with: live OBD measurement once the estimator has
    /// enough samples, otherwise learned history or the HVAC-adjusted baseline.
    private var currentConsumption: Float? {
        if let live = consumptionEstimator.kwhPer100Km { return live }
        return effectiveConsumptionKwhPer100Km(
            ambientTempC: telemetry.ambientTempC,
            learned: learnedConsumption
        )
    }

    /// Average pack temperature for charge-curve derating.
    private var packTempC: Float {
        guard !telemetry.moduleTempsC.isEmpty else { return 25 }
        return Float(telemetry.moduleTempsC.reduce(0, +) / telemetry.moduleTempsC.count)
    }

    /// The plan's legs from `fromAlongKm` onward, cut at the current position
    /// and optionally at a stop boundary. The first remaining leg's elevation
    /// scales with the driven fraction, matching the plan's uniform grade.
    private func remainingLegs(
        of plan: TripPlan,
        fromAlongKm: Float,
        upToKm: Float? = nil
    ) -> [RemainingLeg] {
        var legs: [RemainingLeg] = []
        var cursor: Float = 0
        var started = false
        for leg in plan.legs {
            let legEnd = cursor + leg.distanceKm
            if legEnd <= fromAlongKm {
                cursor = legEnd
                continue
            }
            if let upToKm, cursor >= upToKm { break }
            let start = started ? cursor : fromAlongKm
            let end = min(legEnd, upToKm ?? legEnd)
            let remaining = end - start
            started = true
            guard remaining > 0 else {
                cursor = legEnd
                continue
            }
            let fraction = leg.distanceKm > 0 ? remaining / leg.distanceKm : 1
            let speed = leg.driveMinutes > 0
                ? leg.distanceKm / Float(leg.driveMinutes) * 60
                : 95
            legs.append(RemainingLeg(
                distanceKm: remaining,
                elevationGainM: leg.elevationGainM * fraction,
                speedKph: speed
            ))
            cursor = legEnd
        }
        return legs
    }

    /// Elevation- and behavior-aware arrival estimate for the next stop (when
    /// one lies ahead) and the final destination, or nil when there is no
    /// destination, no SOC, no fresh position, or nothing to predict with.
    private func liveArrivalEstimate() -> LiveArrival? {
        guard let soc = telemetry.socDisplay ?? telemetry.socBms else { return nil }
        guard let position = CarPlayLocation.shared.freshFix else { return nil }

        let usableKwh = Ioniq5RoutingConstants.usableKwhForProfile(
            services.userPreferences.activeProfileId,
            customKwh: services.userPreferences.customUsableBatteryKwh
        )
        let ambient = Float(telemetry.ambientTempC ?? 20)
        let live = consumptionEstimator.kwhPer100Km
        let learned = learnedConsumption
        let baseline = effectiveConsumptionKwhPer100Km(
            ambientTempC: telemetry.ambientTempC,
            learned: nil
        )

        if let plan = lastPlan {
            let routePoints = services.activePlan.currentRoutePoints
            guard !routePoints.isEmpty else { return nil }
            let (alongKm, _) = RouteGeo.projectOntoRoute(
                points: routePoints,
                lat: position.lat,
                lon: position.lon,
                totalKm: plan.totalDistanceKm
            )
            let allRemaining = remainingLegs(of: plan, fromAlongKm: alongKm)
            guard !allRemaining.isEmpty else { return nil }

            let destination = arrivalEstimator.estimate(
                currentSocPercent: soc,
                usableKwh: usableKwh,
                remainingLegs: allRemaining,
                ambientC: ambient,
                liveKwhPer100Km: live,
                learnedKwhPer100Km: learned,
                baselineKwhPer100Km: baseline
            )

            var nextStop: ArrivalEstimate?
            var nextStopName: String?
            var nextStopPlanned: Float?
            if let stop = plan.stops.first(where: { $0.distanceFromOriginKm > alongKm }) {
                let upTo = remainingLegs(
                    of: plan,
                    fromAlongKm: alongKm,
                    upToKm: stop.distanceFromOriginKm
                )
                if !upTo.isEmpty {
                    nextStop = arrivalEstimator.estimate(
                        currentSocPercent: soc,
                        usableKwh: usableKwh,
                        remainingLegs: upTo,
                        ambientC: ambient,
                        liveKwhPer100Km: live,
                        learnedKwhPer100Km: learned,
                        baselineKwhPer100Km: baseline
                    )
                }
                nextStopName = stop.charger.name
                nextStopPlanned = stop.arrivalSoc
            }

            return LiveArrival(
                nextStop: nextStop,
                destination: destination,
                nextStopName: nextStopName,
                nextStopPlannedSoc: nextStopPlanned,
                destinationPlannedSoc: plan.arrivalSoc,
                destinationName: String(localized: "Destination")
            )
        }

        // No plan: the chosen charger pin is a flat single leg — no elevation
        // data exists to do better, so the estimate is behavior-scaled only.
        guard let dest = poiDestination else { return nil }
        let distance = roadDistanceKm(position, dest)
        let flat = RemainingLeg(distanceKm: Float(distance), elevationGainM: 0, speedKph: 95)
        let estimate = arrivalEstimator.estimate(
            currentSocPercent: soc,
            usableKwh: usableKwh,
            remainingLegs: [flat],
            ambientC: ambient,
            liveKwhPer100Km: live,
            learnedKwhPer100Km: learned,
            baselineKwhPer100Km: baseline
        )
        return LiveArrival(
            nextStop: nil,
            destination: estimate,
            nextStopName: nil,
            nextStopPlannedSoc: nil,
            destinationPlannedSoc: nil,
            destinationName: poiDestinationName ?? String(localized: "Destination")
        )
    }

    /// Pushes the latest estimate onto the plan list's live row and caches it
    /// for the status screen. In-place update — no list rebuild, no flicker.
    private func refreshLiveOverlay() {
        if let plan = lastPlan {
            lastPlanDestinationItem?.setDetailText(remainingDistanceText(for: plan))
        }

        let arrival = liveArrivalEstimate()
        lastArrivalEstimate = arrival

        guard let arrival, let liveItem = lastPlanLiveItem else {
            lastPlanLiveItem?.setDetailText("—")
            return
        }

        if let nextStop = arrival.nextStop, let name = arrival.nextStopName {
            var nextText = String(format: String(localized: "~%.0f%%"), nextStop.predictedArrivalSocPercent)
            if let planned = arrival.nextStopPlannedSoc {
                nextText += String(format: String(localized: " (plan %.0f%%)"), planned)
            }
            var destText = String(format: String(localized: "~%.0f%%"), arrival.destination?.predictedArrivalSocPercent ?? 0)
            if let planned = arrival.destinationPlannedSoc {
                destText += String(format: String(localized: " (plan %.0f%%)"), planned)
            }
            liveItem.setDetailText(String(format: String(localized: "%@: %@ · dest %@"), name, nextText, destText))
        } else if let dest = arrival.destination {
            var detail = String(format: String(localized: "~%.0f%%"), dest.predictedArrivalSocPercent)
            if let planned = arrival.destinationPlannedSoc {
                detail += String(format: String(localized: " (plan %.0f%%)"), planned)
            }
            liveItem.setDetailText(String(format: String(localized: "%@: %@"), arrival.destinationName, detail))
        } else {
            liveItem.setDetailText("—")
        }
    }

    /// The remaining-distance string in the driver's unit system. Kept in one
    /// place because three branches of `remainingDistanceText` quote it.
    private func remainingText(km: Double) -> String {
        let formatted = CarPlayMetrics.formatDistance(
            km: km,
            unitSystem: services.userPreferences.unitSystem
        )
        return String(format: String(localized: "%@ remaining"), formatted)
    }

    /// Formats the distance still left on the active route. The plan's total
    /// distance is used until a fresh CarPlay location is available.
    private func remainingDistanceText(for plan: TripPlan) -> String {
        guard let position = CarPlayLocation.shared.freshFix else {
            return remainingText(km: Double(plan.totalDistanceKm))
        }
        let routePoints = services.activePlan.currentRoutePoints
        guard !routePoints.isEmpty else {
            return remainingText(km: Double(plan.totalDistanceKm))
        }
        let (alongKm, _) = RouteGeo.projectOntoRoute(
            points: routePoints,
            lat: position.lat,
            lon: position.lon,
            totalKm: plan.totalDistanceKm
        )
        return remainingText(km: max(Double(plan.totalDistanceKm) - Double(alongKm), 0))
    }

    // MARK: - Occupancy

    /// Polls the first plan stop's surroundings every few minutes. Places bills
    /// per request against the user's own key, so this stays sparse — once every
    /// 4 minutes, and the check itself no-ops without a plan or an API key.
    private func startOccupancyTimer() {
        occupancyTimer = Timer.scheduledTimer(withTimeInterval: 4 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.checkOccupancy()
            }
        }
    }

    private func checkOccupancy() {
        // Per-drive opt-in from the phone's drive-start prompt, gated on Pro and
        // a Google API key. Without all of these the poller stays silent.
        guard services.isPro,
              services.activePlan.currentOccupancyTrackingEnabled,
              let plan = lastPlan,
              let apiKey = services.userPreferences.googleMapsApiKey,
              !apiKey.isEmpty else { return }

        // Check the next unpassed stop along the route, not always the first stop.
        let alongKm: Float
        if let position = CarPlayLocation.shared.freshFix {
            let routePoints = services.activePlan.currentRoutePoints
            if !routePoints.isEmpty {
                let (projected, _) = RouteGeo.projectOntoRoute(
                    points: routePoints,
                    lat: position.lat,
                    lon: position.lon,
                    totalKm: plan.totalDistanceKm
                )
                alongKm = projected
            } else {
                alongKm = 0
            }
        } else {
            alongKm = 0
        }

        guard let nextStop = plan.stops.first(where: { $0.distanceFromOriginKm > alongKm }) else { return }
        guard nextStop.charger.id != lastAlertedStopId else { return }

        let remainingKm = max(Double(nextStop.distanceFromOriginKm - alongKm), 0)
        occupancyTask?.cancel()
        occupancyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            guard let statuses = try? await self.services.occupancy.matchedStatuses(
                for: [nextStop.charger],
                center: LatLon(lat: nextStop.charger.lat, lon: nextStop.charger.lon),
                radiusM: 800,
                apiKey: apiKey
            ),
            !Task.isCancelled,
            let matched = statuses[nextStop.charger.id],
                  matched.isOccupied else { return }

            self.lastAlertedStopId = nextStop.charger.id
            let distance = CarPlayMetrics.formatDistance(
                km: remainingKm,
                unitSystem: self.services.userPreferences.unitSystem
            )
            let alert = CPAlertTemplate(
                titleVariants: [
                    String(
                        format: String(localized: "%@ (%@ away) is full — no available connectors."),
                        nextStop.charger.name,
                        distance
                    ),
                    String(
                        format: String(localized: "%@ is full (%@ away)."),
                        nextStop.charger.name,
                        distance
                    ),
                    String(localized: "Next stop is full")
                ],
                actions: [CPAlertAction(title: String(localized: "OK"), style: .default, handler: { [weak self] _ in
                    self?.interfaceController.dismissTemplate(animated: true, completion: nil)
                })]
            )
            await self.presentAlert(alert)
        }
    }

    // MARK: - Formatting

    private func format(_ value: Float?, _ unit: String, decimals: Int) -> String {
        guard let value else { return "—" }
        return String(format: "%.\(decimals)f %@", value, unit)
    }
}

// MARK: - Helpers

// MARK: - Range calculation helpers
//
// Mirrors Android Auto's ChargerReach.kt — same constants, same multi-step
// estimation: learn from trip history, adjust for HVAC, compute range.

/// Baseline consumption matching the Android Auto dashboard range tile.
private let baseConsumptionKwhPer100Km: Float = 19

/// Straight-line distance under-reads by ~1.3× on mixed road networks.
/// Kept as a constant even though CarPlay doesn't use it directly, so the
/// consumption logic stays identical to the Android source.
private let roadDetourFactor: Float = 1.3

/// Speed assumed when converting HVAC draw (W) into kWh/100 km.
private let assumedSpeedKph: Float = 60

/// HVAC load already inside `baseConsumptionKwhPer100Km` (19 kWh/100 km at 20°C).
private let baselineHvacW: Double = hvacPowerW(ambientC: 20)

/// Driving distance required before the driver's own efficiency is trusted.
private let learnedConsumptionMinKm: Float = 50

/// How far back trip history is drawn from for the learned figure (60 days).
private let learnedConsumptionWindow: TimeInterval = 60 * 24 * 60 * 60

/// Sanity band for a learned figure.
private let plausibleConsumptionRange: ClosedRange<Float> = 8...40

/// The driver's own recent consumption from logged trip history, or nil
/// when there is not enough data.
/// Mirrors Android's `learnedConsumptionKwhPer100Km()` in ChargerReach.kt.
private func learnedConsumptionKwhPer100Km(trips: [TripEntity]) -> Float? {
    let cutoff = Date().addingTimeInterval(-learnedConsumptionWindow)
    let recent = trips.filter { $0.startTime >= cutoff && $0.endTime != nil }
    let distanceKm = recent.reduce(0) { $0 + $1.distanceKm }
    let energyKwh = recent.reduce(0) { $0 + $1.energyUsedKwh }
    guard distanceKm >= learnedConsumptionMinKm, energyKwh > 0 else { return nil }
    let consumption = (energyKwh / distanceKm * 100)
    return plausibleConsumptionRange.contains(consumption) ? consumption : nil
}

/// Effective consumption for current conditions. Learned data wins outright
/// (it already includes real HVAC draw); otherwise the baseline is adjusted
/// for extreme temperatures.
/// Mirrors Android's `effectiveConsumptionKwhPer100Km()` in ChargerReach.kt.
private func effectiveConsumptionKwhPer100Km(
    ambientTempC: Int?,
    learned: Float?
) -> Float {
    if let learned { return learned }
    guard let ambientTempC else { return baseConsumptionKwhPer100Km }
    let excessHvacW = max(hvacPowerW(ambientC: Float(ambientTempC)) - baselineHvacW, 0)
    let hvacKwhPer100Km = Float((excessHvacW / 1000) / Double(assumedSpeedKph) * 100)
    return baseConsumptionKwhPer100Km + hvacKwhPer100Km
}

/// Range remaining at `socPercent` of a `usableKwh` pack, in km.
/// Superseded by `CarPlayMetrics.estimatedRangeKm`, which also rejects an
/// unusable pack size; kept here only as the doc-comment trail for the Android
/// `ChargerReach.kt` counterpart.

// MARK: - Charger reachability
//
// Mirrors Android Auto's ChargerReach.kt — ranks chargers by whether the
// current charge can actually reach them.

/// How comfortably a charger can be reached on the current charge.
enum Reach: Comparable {
    case comfortable
    case tight
    case outOfRange
    case unknown
}

/// A charger with estimated reachability data.
struct ChargerCandidate {
    let charger: Charger
    let straightLineKm: Double
    let driveKm: Double
    let arrivalSoc: Float?
    let reach: Reach

    var isUltraFast: Bool { charger.maxPowerKw >= ultraFastKw }
}

private let ultraFastKw: Float = 150
private let comfortReserveSoc: Float = 10
private let searchRadiusKm: Double = 30

/// SOC-aware ranking of nearby chargers.
/// Mirrors Android's `rankChargers()` in ChargerReach.kt.
private func rankChargers(
    chargers: [Charger],
    origin: LatLon,
    socPercent: Float?,
    usableKwh: Float,
    ambientTempC: Int? = nil,
    learnedKwhPer100Km: Float? = nil,
    liveKwhPer100Km: Float? = nil
) -> [ChargerCandidate] {
    // A live OBD measurement already contains this drive's real HVAC draw and
    // driving style, so it wins outright; learned history and the baseline are
    // the fallbacks for before the estimator has warmed up.
    let consumption = liveKwhPer100Km
        ?? effectiveConsumptionKwhPer100Km(ambientTempC: ambientTempC, learned: learnedKwhPer100Km)

    return chargers
        .map { charger in
            let straightLineKm = approxDistanceKm(origin, LatLon(lat: charger.lat, lon: charger.lon))
            let driveKm = straightLineKm * Double(roadDetourFactor)
            // Nil means "cannot say", which becomes `.unknown`. Dividing by a
            // cleared pack size used to produce -infinity, reported as the very
            // confident "out of range".
            let arrivalSoc = CarPlayMetrics.arrivalSocPercent(
                socPercent: socPercent,
                driveKm: driveKm,
                usableKwh: Double(usableKwh),
                consumptionKwhPer100Km: Double(consumption)
            )
            return ChargerCandidate(
                charger: charger,
                straightLineKm: straightLineKm,
                driveKm: driveKm,
                arrivalSoc: arrivalSoc,
                reach: arrivalSoc.map { $0 >= comfortReserveSoc ? .comfortable : $0 > 0 ? .tight : .outOfRange } ?? .unknown
            )
        }
        .sorted { a, b in
            if a.reach != b.reach { return a.reach < b.reach }
            return a.straightLineKm < b.straightLineKm
        }
}

/// Equirectangular approximation — accurate well past the ~10 km radius this
/// screen queries, and cheap enough to run per charger on every invalidate.
/// Mirrors Android's `approxDistanceKm()` in ChargerReach.kt.
private func approxDistanceKm(_ a: LatLon, _ b: LatLon) -> Double {
    let dLat = (a.lat - b.lat) * 111.0
    let dLon = (a.lon - b.lon) * 111.0 * cos((a.lat + b.lat) / 2 * .pi / 180)
    return sqrt(dLat * dLat + dLon * dLon)
}

enum ConnectionLabel {
    static func text(for state: ObdConnectionState) -> String {
        switch state {
        case .connected: return String(localized: "Connected")
        case .scanning: return String(localized: "Scanning")
        case .connecting: return String(localized: "Connecting")
        case .initializing: return String(localized: "Starting")
        case .error: return String(localized: "Error")
        case .disconnected: return String(localized: "Offline")
        }
    }
}
