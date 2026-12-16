import Combine
import CorePersistence
import CoreDomain
import CoreRouting
import Foundation

/// Live dashboard state, driven by the shared telemetry repository.
@Observable
@MainActor
final class DashboardViewModel {

    private(set) var telemetry = VehicleTelemetry()
    private(set) var connectionState: ObdConnectionState = .disconnected
    private(set) var vehicleName: String
    private(set) var activeProfileId: String
    private(set) var driveSide: DriveSide = DriveSide.defaultForDevice()
    private(set) var customUsableBatteryKwh: Float?
    private(set) var unitSystem: UnitSystem = .metric
    private(set) var thermalTip: String?
    private(set) var isPro = false
    private(set) var aiKey: String?
    private(set) var aiProvider = AiProvider.gemini
    private(set) var aiFeaturesEnabled = true
    private(set) var recentTrips: [TripEntity] = []
    private(set) var isReconnecting = false

    private let thermalAdvisor = ThermalAdvisor()
    private let services: AppServices
    private var cancellables = Set<AnyCancellable>()

    init(services: AppServices) {
        self.services = services

        // Set initial vehicle name from current preferences
        let initialPrefs = services.preferences.currentPreferences
        self.vehicleName = Ioniq5Constants.vehicleNameFor(initialPrefs.activeProfileId)
        self.activeProfileId = initialPrefs.activeProfileId
        self.driveSide = initialPrefs.driveSide
        self.customUsableBatteryKwh = initialPrefs.customUsableBatteryKwh
        self.unitSystem = initialPrefs.unitSystem
        self.aiKey = initialPrefs.aiKey
        self.aiProvider = initialPrefs.aiProvider
        self.aiFeaturesEnabled = initialPrefs.aiFeaturesEnabled
        services.telemetry.state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] sample in
                guard let self else { return }
                self.telemetry = sample
                self.thermalTip = self.thermalAdvisor.evaluate(telemetry: sample)
            }
            .store(in: &cancellables)

        services.telemetry.connectionState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.connectionState = $0 }
            .store(in: &cancellables)

        services.preferences.preferences
            .receive(on: DispatchQueue.main)
            .sink { [weak self] prefs in
                guard let self else { return }
                self.vehicleName = Ioniq5Constants.vehicleNameFor(prefs.activeProfileId)
                self.activeProfileId = prefs.activeProfileId
                self.driveSide = prefs.driveSide
                self.customUsableBatteryKwh = prefs.customUsableBatteryKwh
                self.unitSystem = prefs.unitSystem
                self.aiKey = prefs.aiKey
                self.aiProvider = prefs.aiProvider
                self.aiFeaturesEnabled = prefs.aiFeaturesEnabled
            }
            .store(in: &cancellables)

        services.entitlement.isPro
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.isPro = $0 }
            .store(in: &cancellables)
    }

    // MARK: - Derived display values

    /// Display SOC preferred; BMS SOC is the raw pack value and reads a few
    /// percent lower, so it belongs in the stat row rather than the ring.
    var socPercent: Float? { telemetry.socDisplay ?? telemetry.socBms }

    func toggleDriveSide() {
        let next: DriveSide = driveSide.isRhd ? .lhd : .rhd
        driveSide = next
        Task {
            await services.preferences.update { current in
                var updated = current
                updated.driveSide = next
                return updated
            }
        }
    }

    var packTempC: Int? {
        guard !telemetry.moduleTempsC.isEmpty else { return nil }
        return telemetry.moduleTempsC.reduce(0, +) / telemetry.moduleTempsC.count
    }

    /// Regen is power flowing back into the pack. With the formula
    /// `pack_current = -(A*256+B)/10`, discharge current reads negative;
    /// regen/charge current reads positive. So positive power = energy
    /// flowing IN. The difference between regen and charging is whether the car
    /// is stationary, and for how long — `DriveMonitor` makes that call, and
    /// `ConnectedCarService` publishes its verdict as `isCharging` here.
    /// Mutually exclusive: if charging, this is always false.
    var isRegenerating: Bool {
        guard !telemetry.isCharging, let power = telemetry.powerKw else { return false }
        return power > 0
    }

    /// True when the vehicle is actively DC fast-charging, which gates the charge
    /// curve card on the dashboard.
    var isDcCharging: Bool {
        telemetry.isCharging
            && telemetry.chargeType == .dc
            && (telemetry.powerKw.map { abs($0) > 0 } ?? false)
    }

    // MARK: - Range

    /// The driver's own consumption over the last 30 days, or nil until they have
    /// logged enough distance for the average to mean anything. Trips shorter than
    /// a cold-start HVAC cycle would otherwise dominate it.
    /// Mirrors Android's `measuredEfficiency` in `DashboardScreen.kt`.
    var measuredConsumptionKwhPer100km: Float? {
        let cutoff = Date().addingTimeInterval(-measuredConsumptionWindow)
        let recent = recentTrips.filter { $0.startTime >= cutoff && $0.endTime != nil }
        let km = recent.reduce(Float(0)) { $0 + $1.distanceKm }
        guard km >= minMeasuredKm else { return nil }
        let kwh = recent.reduce(Float(0)) { $0 + $1.energyUsedKwh }
        return kwh > 0 ? kwh / km * 100 : nil
    }

    /// Remaining range for the *selected* vehicle profile at the driver's own
    /// measured consumption. Nil while SOC is unknown — the hero card shows
    /// nothing rather than a placeholder distance.
    var rangeEstimate: RangeEstimate? {
        estimateRange(
            socPercent: socPercent,
            usableKwh: Ioniq5Constants.usableKwhForProfile(
                activeProfileId,
                customKwh: customUsableBatteryKwh
            ),
            measuredKwhPer100km: measuredConsumptionKwhPer100km
        )
    }

    /// Range for the hero card pill, in the active unit system. A figure derived
    /// from a default consumption number is marked `(est.)` rather than passed off
    /// as a reading — the distinction Android draws with `RangeSource`.
    var rangeText: String? {
        guard let estimate = rangeEstimate else { return nil }
        let distance = distanceRounded(estimate.distanceKm)
        switch estimate.source {
        case .measured: return distance
        case .nominal: return "\(distance) (est.)"
        }
    }

    /// Spoken form of `rangeText`, which reads the source out rather than
    /// abbreviating it.
    var rangeAccessibilityText: String? {
        guard let estimate = rangeEstimate else { return nil }
        let distance = distanceRounded(estimate.distanceKm)
        switch estimate.source {
        case .measured: return "\(distance) range, from your recent driving"
        case .nominal: return "\(distance) range, estimated"
        }
    }

    var hasData: Bool { connectionState == .connected }

    var hasSavedAdapter: Bool { services.hasSavedAdapter }

    /// Reconnects to the saved OBD adapter directly from the dashboard without
    /// requiring a trip to the Settings tab.
    func reconnectSavedAdapter() async {
        guard !isReconnecting else { return }
        let prefs = services.preferences.currentPreferences
        guard let address = prefs.lastObdDeviceAddress, !address.isEmpty else { return }
        isReconnecting = true
        defer { isReconnecting = false }
        _ = await services.connect(to: ObdDevice(
            name: prefs.lastObdDeviceName ?? "OBD Adapter",
            address: address,
            type: ObdDeviceType(rawValue: prefs.lastObdTransportType ?? "") ?? .ble,
            isPaired: true
        ))
    }

    /// True once any real sample has landed. Separates "never connected, every tile
    /// is an em dash" from "connected earlier, these are the last readings" — the
    /// two deserve very different screens.
    var hasEverReceivedData: Bool { socPercent != nil || telemetry.packVoltage != nil }

    /// How stale the readings are, for the banner shown after the adapter drops.
    var lastUpdatedText: String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter.localizedString(for: telemetry.timestamp, relativeTo: Date())
    }

    // MARK: - Trip data (since-charge stats)

    /// True when trip odometer/energy data is available to show.
    var hasTripData: Bool { false }

    var tripDistanceText: String { distanceKm(nil) }
    var tripEnergyText: String { "— kWh" }
    var tripDurationText: String? { nil }

    /// Loads recent trips from the trip log. Call when the dashboard appears or
    /// trips may have changed.
    ///
    /// Only the 30-day measurement window is fetched: both consumers of
    /// `recentTrips` (measured consumption and the AI digest, whose longest
    /// period is monthly = 30 days) filter to that window anyway.
    func refreshTrips() {
        let cutoff = Date().addingTimeInterval(-measuredConsumptionWindow)
        recentTrips = (try? services.tripLog.trips(since: cutoff)) ?? []
    }
}

// MARK: - Formatting

extension DashboardViewModel {

    /// Renders an optional measurement, falling back to an em dash so tiles keep
    /// their layout before the first sample arrives.
    static func format(_ value: Float?, unit: String, decimals: Int = 0) -> String {
        guard let value else { return "—" }
        return String(format: "%.\(decimals)f %@", value, unit)
    }

    func tirePressure(_ kpa: Float?) -> String {
        guard let kpa else { return "—" }
        return unitSystem == .imperial
            ? String(format: "%.0f", kpa * 0.145038)
            : String(format: "%.0f", kpa)
    }

    var tirePressureUnit: String { unitSystem == .imperial ? "PSI" : "kPa" }

    func temperature(_ celsius: Float?) -> String {
        guard let celsius else { return "—" }
        return unitSystem == .imperial
            ? String(format: "%.0f°F", celsius * 9 / 5 + 32)
            : String(format: "%.0f°C", celsius)
    }

    // MARK: Distance & efficiency

    /// km → mi when imperial; identity otherwise.
    func distanceKm(_ km: Float?) -> String {
        guard let km else { return "—" }
        return unitSystem == .imperial
            ? String(format: "%.1f mi", km * 0.621371)
            : String(format: "%.1f km", km)
    }

    var distanceUnit: String { unitSystem == .imperial ? "mi" : "km" }

    /// Whole-unit distance, for figures where a decimal implies precision the
    /// number does not have (range estimates). Mirrors Android's
    /// `formatDistanceRounded`.
    func distanceRounded(_ km: Float?) -> String {
        guard let km else { return "—" }
        return unitSystem == .imperial
            ? String(format: "%.0f mi", km * 0.621371)
            : String(format: "%.0f km", km)
    }

    /// kWh/100km → mi/kWh when imperial.
    func efficiency(_ kwhPer100km: Float?) -> String {
        guard let v = kwhPer100km, v > 0 else { return "—" }
        return unitSystem == .imperial
            ? String(format: "%.1f mi/kWh", 62.1371 / v)
            : String(format: "%.1f kWh/100km", v)
    }

    /// Speed in the active unit system.
    func speed(_ kph: Float?) -> String {
        guard let kph else { return "—" }
        return unitSystem == .imperial
            ? String(format: "%.0f mph", kph * 0.621371)
            : String(format: "%.0f km/h", kph)
    }

    /// Odometer in the active unit system.
    func odometer(_ km: Int?) -> String {
        guard let km else { return "—" }
        return unitSystem == .imperial
            ? String(format: "%.0f mi", Float(km) * 0.621371)
            : String(format: "%d km", km)
    }
}
