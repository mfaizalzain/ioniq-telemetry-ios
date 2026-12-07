import Combine
import CoreDomain
import Foundation
import os
import SwiftData

private let log = Logger(subsystem: "com.fmz.ioniqtelemetry.data", category: "trips")

/// Samples buffered before a batched write — ~1 minute of driving at 1 Hz.
private let sampleFlushBatch = 60

/// Minimum interval between intermediate SQLite commits while charging.
private let chargePersistInterval: TimeInterval = 30

/// Minimum SOC drop (percent) before a SOC-delta energy figure is preferred.
private let socDeltaMinTrusted: Float = 3

/// Bands for comparable DC charge sessions.
private let comparableSocRange: ClosedRange<Float> = 10...45
private let comparableTempRange: ClosedRange<Float> = 15...35
private let minSessionsPerSide = 3

// MARK: - Data Types

/// Trend in DC charge acceptance — how peak charging power has changed over time.
public struct ChargeAcceptanceTrend: Sendable, Equatable {
    public let recentPeakKw: Float
    public let baselinePeakKw: Float
    public let recentSessions: Int
    public let baselineSessions: Int

    /// Negative means acceptance has fallen since the baseline period.
    public var changePercent: Float {
        baselinePeakKw > 0 ? (recentPeakKw - baselinePeakKw) / baselinePeakKw * 100 : 0
    }

    public init(recentPeakKw: Float, baselinePeakKw: Float, recentSessions: Int, baselineSessions: Int) {
        self.recentPeakKw = recentPeakKw
        self.baselinePeakKw = baselinePeakKw
        self.recentSessions = recentSessions
        self.baselineSessions = baselineSessions
    }
}

/// Aggregate stats for a set of trips.
public struct TripSummary: Sendable, Equatable {
    public let totalTrips: Int
    public let totalDistanceKm: Float
    public let totalEnergyKwh: Float
    public let avgEfficiencyKwhPer100km: Float?

    public init(totalTrips: Int, totalDistanceKm: Float, totalEnergyKwh: Float, avgEfficiencyKwhPer100km: Float?) {
        self.totalTrips = totalTrips
        self.totalDistanceKm = totalDistanceKm
        self.totalEnergyKwh = totalEnergyKwh
        self.avgEfficiencyKwhPer100km = avgEfficiencyKwhPer100km
    }
}

// MARK: - TripLogRepository

/// Plain value snapshot of a sample kept in memory before persistence or during undo.
private struct BufferedSample: Sendable {
    let bufferId: UUID
    let tripId: String
    let timestamp: Date
    let soc: Float?
    let powerKw: Float?
    let speedKph: Float?
    let lat: Double?
    let lon: Double?
    let elevationM: Float?
    let ambientTempC: Float?
    let packTempC: Float?

    init(
        bufferId: UUID = UUID(),
        tripId: String,
        timestamp: Date,
        soc: Float? = nil,
        powerKw: Float? = nil,
        speedKph: Float? = nil,
        lat: Double? = nil,
        lon: Double? = nil,
        elevationM: Float? = nil,
        ambientTempC: Float? = nil,
        packTempC: Float? = nil
    ) {
        self.bufferId = bufferId
        self.tripId = tripId
        self.timestamp = timestamp
        self.soc = soc
        self.powerKw = powerKw
        self.speedKph = speedKph
        self.lat = lat
        self.lon = lon
        self.elevationM = elevationM
        self.ambientTempC = ambientTempC
        self.packTempC = packTempC
    }

    init(_ entity: SampleEntity) {
        self.init(
            tripId: entity.tripId,
            timestamp: entity.timestamp,
            soc: entity.soc,
            powerKw: entity.powerKw,
            speedKph: entity.speedKph,
            lat: entity.lat,
            lon: entity.lon,
            elevationM: entity.elevationM,
            ambientTempC: entity.ambientTempC,
            packTempC: entity.packTempC
        )
    }

    var entity: SampleEntity {
        SampleEntity(
            tripId: tripId,
            timestamp: timestamp,
            soc: soc,
            powerKw: powerKw,
            speedKph: speedKph,
            lat: lat,
            lon: lon,
            elevationM: elevationM,
            ambientTempC: ambientTempC,
            packTempC: packTempC
        )
    }
}

/// Trip and sample logging with retention policy: 1 Hz while a trip is active,
/// downsampled to 0.1 Hz on completion, purged at 90/365 days.
public final class TripLogRepository: @unchecked Sendable {
    private let modelContext: ModelContext
    private let entitlement: EntitlementRepository
    private let preferencesRepository: PreferencesRepository

    // Lock protecting all mutable in-memory trip, charge, and sample buffer state.
    private let stateLock = NSLock()
    private var pendingSamples: [BufferedSample] = []

    /// Samples of the most recently deleted trip, retained so undo restores the
    /// full route and charts rather than a bare trip row. Capped to one trip to
    /// prevent unbounded memory growth.
    private var deletedTripSamples: [String: [BufferedSample]] = [:]

    // Active trip state
    private var activeTripId: String?
    private var tripStartSocDisplay: Float?
    private var tripStartSocBms: Float?
    private var tripStartTime: Date = Date()
    private var lastSampleAt: Date = Date(timeIntervalSince1970: 0)
    private var startOdometerKm: Int?
    private var grossEnergyConsumedKwh: Double = 0
    private var regenEnergyKwh: Double = 0
    private var netEnergyConsumedKwh: Double = 0
    private var lastTimestamp: Date = Date(timeIntervalSince1970: 0)
    private var gpsDistanceKm: Double = 0
    private var lastLat: Double?
    private var lastLon: Double?

    // Charge session state
    private var activeChargeSessionId: String?
    private var chargeStartTime: Date = Date()
    private var chargeStartSoc: Float = 0
    private var chargePeakPowerKw: Float = 0
    private var chargeEnergyAddedKwh: Double = 0
    private var chargePackTempStartC: Float?
    private var chargePowerSamplesCount: Int = 0
    private var chargePowerSum: Double = 0
    private var chargeType: String = "DC"
    private var lastChargeTimestamp: Date = Date(timeIntervalSince1970: 0)
    private var lastChargePersistAt: Date = Date(timeIntervalSince1970: 0)

    /// Time source for testing; production uses real clock.
    var clock: () -> Date = { Date() }

    // MARK: - Init

    public init(
        modelContext: ModelContext,
        entitlement: EntitlementRepository,
        preferencesRepository: PreferencesRepository
    ) {
        self.modelContext = modelContext
        self.entitlement = entitlement
        self.preferencesRepository = preferencesRepository
    }

    // MARK: - Public API

    /// All logged trips, newest first.
    ///
    /// Pass `since` and/or `limit` when the caller only needs a slice —
    /// e.g. CarPlay refreshes every 2 s while driving, and a full-history
    /// fetch on each tick is wasted work once the log grows. Both are applied
    /// in the store, not after fetching.
    public func trips(since: Date? = nil, limit: Int? = nil) throws -> [TripEntity] {
        var descriptor = FetchDescriptor<TripEntity>(sortBy: [SortDescriptor(\.startTime, order: .reverse)])
        if let since {
            descriptor.predicate = #Predicate<TripEntity> { $0.startTime >= since }
        }
        if let limit {
            descriptor.fetchLimit = limit
        }
        return try modelContext.fetch(descriptor)
    }

    public func chargeSessions() throws -> [ChargeSessionEntity] {
        let descriptor = FetchDescriptor<ChargeSessionEntity>(sortBy: [SortDescriptor(\.startTime, order: .reverse)])
        return try modelContext.fetch(descriptor)
    }

    public func samplesForTrip(tripId: String) throws -> [SampleEntity] {
        try flushPendingSamples()
        let descriptor = FetchDescriptor<SampleEntity>(
            predicate: #Predicate { $0.tripId == tripId },
            sortBy: [SortDescriptor(\.timestamp)]
        )
        return try modelContext.fetch(descriptor)
    }

    /// Net elevation change across a trip's samples (last minus first GPS
    /// altitude), in the chronological order `samplesForTrip` returns. Used by
    /// the calibration fit so a mountainous drive is credited as a climb rather
    /// than misread as a car that suddenly burns 30 kWh/100 km.
    public func netElevationGainM(tripId: String) throws -> Float? {
        let elevations = try samplesForTrip(tripId: tripId).compactMap(\.elevationM)
        guard let first = elevations.first, let last = elevations.last else { return nil }
        return last - first
    }

    public func tripById(_ id: String) throws -> TripEntity? {
        let descriptor = FetchDescriptor<TripEntity>(predicate: #Predicate { $0.id == id })
        return try modelContext.fetch(descriptor).first
    }

    public func deleteChargeSession(id: String) throws {
        let descriptor = FetchDescriptor<ChargeSessionEntity>(predicate: #Predicate { $0.id == id })
        if let entity = try modelContext.fetch(descriptor).first {
            modelContext.delete(entity)
            try modelContext.save()
        }
    }

    public func setTripNote(id: String, note: String?) throws {
        let cleaned = note?.trimmingCharacters(in: .whitespaces)
        let effectiveNote = cleaned.flatMap { $0.isEmpty ? nil : $0 }
        if let trip = try tripById(id) {
            trip.note = effectiveNote
            try modelContext.save()
        }
    }

    public func getTripSummary(from startTime: Date, to endTime: Date) throws -> TripSummary {
        let descriptor = FetchDescriptor<TripEntity>(
            predicate: #Predicate { $0.startTime >= startTime && $0.startTime < endTime },
            sortBy: [SortDescriptor(\.startTime, order: .reverse)]
        )
        let trips = try modelContext.fetch(descriptor)
        let totalDistance = trips.reduce(0) { $0 + $1.distanceKm }
        let totalEnergy = trips.reduce(0) { $0 + $1.energyUsedKwh }
        let avgEff: Float? = totalDistance > 0 ? (totalEnergy / totalDistance * 100) : nil
        return TripSummary(
            totalTrips: trips.count,
            totalDistanceKm: totalDistance,
            totalEnergyKwh: totalEnergy,
            avgEfficiencyKwhPer100km: avgEff
        )
    }

    public func chargeAcceptanceTrend() throws -> ChargeAcceptanceTrend? {
        let descriptor = FetchDescriptor<ChargeSessionEntity>(sortBy: [SortDescriptor(\.startTime)])
        let allSessions = try modelContext.fetch(descriptor)

        let comparable = allSessions
            .filter { $0.chargeType == "DC" }
            .filter { comparableSocRange.contains($0.startSoc) }
            .filter { $0.packTempStartC == nil || comparableTempRange.contains($0.packTempStartC!) }
            .filter { $0.peakPowerKw > 0 }

        guard comparable.count >= minSessionsPerSide * 2 else { return nil }

        let midpoint = comparable.count / 2
        let baseline = Array(comparable.prefix(midpoint))
        let recent = Array(comparable.suffix(from: midpoint))
        guard baseline.count >= minSessionsPerSide, recent.count >= minSessionsPerSide else { return nil }

        return ChargeAcceptanceTrend(
            recentPeakKw: median(recent.map(\.peakPowerKw)),
            baselinePeakKw: median(baseline.map(\.peakPowerKw)),
            recentSessions: recent.count,
            baselineSessions: baseline.count
        )
    }

    public func deleteTrip(id: String) throws {
        stateLock.withLock {
            if id == activeTripId { activeTripId = nil }
            pendingSamples.removeAll { $0.tripId == id }
        }
        // Hold detached copies of the samples so an immediate undo restores the
        // full route and charts. Keep only the most recent deleted trip in memory.
        let sampleDescriptor = FetchDescriptor<SampleEntity>(predicate: #Predicate { $0.tripId == id })
        let samples = try modelContext.fetch(sampleDescriptor)
        let detached = samples.map(BufferedSample.init)
        stateLock.withLock {
            deletedTripSamples = [id: detached]
        }
        for sample in samples {
            modelContext.delete(sample)
        }
        // Delete trip
        let tripDescriptor = FetchDescriptor<TripEntity>(predicate: #Predicate { $0.id == id })
        if let trip = try modelContext.fetch(tripDescriptor).first {
            modelContext.delete(trip)
        }
        try modelContext.save()
    }

    public func restoreTrip(_ trip: TripEntity) throws {
        // Restore the samples captured at delete time so undo brings back the
        // route and charts, not a bare trip row. Fresh instances get fresh
        // persistent ids; the tripId link is what matters.
        let samples = stateLock.withLock {
            deletedTripSamples.removeValue(forKey: trip.id) ?? []
        }
        // A deleted model object cannot be re-inserted — SwiftData silently drops
        // the insert. Rebuild a fresh instance with the same values.
        let restored = TripEntity(
            id: trip.id, startTime: trip.startTime, endTime: trip.endTime,
            startSoc: trip.startSoc, endSoc: trip.endSoc,
            distanceKm: trip.distanceKm, energyUsedKwh: trip.energyUsedKwh,
            avgConsumptionKwhPer100km: trip.avgConsumptionKwhPer100km,
            ambientTempAvgC: trip.ambientTempAvgC, note: trip.note,
            aiBriefing: trip.aiBriefing
        )
        modelContext.insert(restored)
        for sample in samples { modelContext.insert(sample.entity) }
        try modelContext.save()
    }

    /// Writes any buffered samples. Called before every read of sample data, on trip end,
    /// and during teardown so an in-progress trip does not lose its tail.
    public func flushPendingSamples() throws {
        let batch = stateLock.withLock { pendingSamples }
        guard !batch.isEmpty else { return }

        var inserted: [SampleEntity] = []
        inserted.reserveCapacity(batch.count)
        for sample in batch {
            let entity = sample.entity
            modelContext.insert(entity)
            inserted.append(entity)
        }
        do {
            try modelContext.save()
        } catch {
            for entity in inserted {
                modelContext.delete(entity)
            }
            throw error
        }

        let flushedIds = Set(batch.map(\.bufferId))
        stateLock.withLock {
            pendingSamples.removeAll { flushedIds.contains($0.bufferId) }
        }
    }

    // MARK: - Trip Lifecycle

    public func startTrip(telemetry: VehicleTelemetry) throws {
        try flushPendingSamples()
        let id = UUID().uuidString
        let now = clock()
        let startSoc: Float = stateLock.withLock {
            activeTripId = id
            tripStartTime = now
            tripStartSocDisplay = telemetry.socDisplay
            tripStartSocBms = telemetry.socBms
            startOdometerKm = telemetry.odometerKm
            grossEnergyConsumedKwh = 0
            regenEnergyKwh = 0
            netEnergyConsumedKwh = 0
            lastTimestamp = Date(timeIntervalSince1970: 0)
            lastSampleAt = Date(timeIntervalSince1970: 0)
            gpsDistanceKm = 0
            lastLat = nil
            lastLon = nil
            return (tripStartSocDisplay ?? tripStartSocBms) ?? 0
        }

        let trip = TripEntity(
            id: id,
            startTime: now,
            startSoc: startSoc
        )
        modelContext.insert(trip)
        try modelContext.save()
    }

    /// Record at 1 Hz for the active trip & charge tracking.
    public func onTelemetry(
        telemetry: VehicleTelemetry,
        lat: Double?,
        lon: Double?,
        inVehicle: Bool = false,
        elevationM: Float? = nil
    ) throws {
        let now = clock()
        updateChargeSession(telemetry: telemetry, now: now, inVehicle: inVehicle)

        let shouldFlush: Bool = stateLock.withLock {
            guard let tripId = activeTripId else { return false }

            // Latch odometer from first frame that carries one
            if startOdometerKm == nil { startOdometerKm = telemetry.odometerKm }
            if tripStartSocDisplay == nil { tripStartSocDisplay = telemetry.socDisplay }
            if tripStartSocBms == nil { tripStartSocBms = telemetry.socBms }

            // Accumulate GPS distance. Always advance lastLat/lastLon after computing
            // dist so a >500m tunnel or GPS gap never freezes accumulation for the rest
            // of the trip.
            if let lat, let lon {
                if let pLat = lastLat, let pLon = lastLon {
                    let dist = haversineKm(lat1: pLat, lon1: pLon, lat2: lat, lon2: lon)
                    if dist >= 0.001 && dist <= 0.5 {
                        gpsDistanceKm += dist
                    }
                }
                lastLat = lat
                lastLon = lon
            }

            // Integrate power continuously
            let power = telemetry.powerKw
            if let power, lastTimestamp.timeIntervalSince1970 > 0 {
                let dtHours = now.timeIntervalSince(lastTimestamp) / 3600.0
                if dtHours > 0 && dtHours <= (60.0 / 3600.0) {
                    let energy = Double(power) * dtHours
                    if power < 0 {
                        grossEnergyConsumedKwh += -energy
                        netEnergyConsumedKwh += -energy
                    } else {
                        let speed = telemetry.speedKph
                        let moving = speed == nil || speed! > 3
                        if moving {
                            regenEnergyKwh += energy
                            netEnergyConsumedKwh = max(netEnergyConsumedKwh - energy, 0)
                        }
                    }
                }
            }
            lastTimestamp = now

            // 1 Hz sample gate
            if now.timeIntervalSince(lastSampleAt) < 1.0 { return false }
            lastSampleAt = now

            let sample = BufferedSample(
                tripId: tripId,
                timestamp: now,
                soc: telemetry.socDisplay ?? telemetry.socBms,
                powerKw: telemetry.powerKw,
                speedKph: telemetry.speedKph,
                lat: lat,
                lon: lon,
                elevationM: elevationM,
                ambientTempC: telemetry.ambientTempC.map { Float($0) },
                packTempC: telemetry.moduleTempsC.max().map { Float($0) }
            )

            pendingSamples.append(sample)
            return pendingSamples.count >= sampleFlushBatch
        }

        if shouldFlush { try flushPendingSamples() }
    }

    public func endTrip(telemetry: VehicleTelemetry) async throws {
        struct ActiveSnapshot: Sendable {
            let tripId: String
            let startOdometerKm: Int?
            let gpsDistanceKm: Double
            let tripStartSocDisplay: Float?
            let tripStartSocBms: Float?
            let netEnergyConsumedKwh: Double
        }

        let snapshot: ActiveSnapshot? = stateLock.withLock {
            guard let tripId = activeTripId else { return nil }
            activeTripId = nil
            return ActiveSnapshot(
                tripId: tripId,
                startOdometerKm: startOdometerKm,
                gpsDistanceKm: gpsDistanceKm,
                tripStartSocDisplay: tripStartSocDisplay,
                tripStartSocBms: tripStartSocBms,
                netEnergyConsumedKwh: netEnergyConsumedKwh
            )
        }
        guard let snapshot else { return }

        // Read preferences off MainActor before hopping onto MainActor for SwiftData work.
        let prefs = await withCheckedContinuation { (continuation: CheckedContinuation<UserPreferences, Never>) in
            var cancellable: AnyCancellable?
            cancellable = preferencesRepository.preferences
                .prefix(1)
                .sink { value in
                    continuation.resume(returning: value)
                    _ = cancellable
                }
        }
        let usableKwh = Ioniq5Constants.usableKwhForProfile(
            prefs.activeProfileId,
            customKwh: prefs.customUsableBatteryKwh
        )
        let endTime = clock()

        let finalized: Bool = try await MainActor.run {
            try flushPendingSamples()

            guard let trip = try tripById(snapshot.tripId) else { return false }
            let samples = try samplesForTrip(tripId: snapshot.tripId)

            // Distance calculation
            let odoDelta: Int? = {
                guard let odoStart = snapshot.startOdometerKm,
                      let odoEnd = telemetry.odometerKm,
                      odoEnd >= odoStart
                else { return nil }
                return odoEnd - odoStart
            }()
            let sampleDist = estimateDistanceKm(samples: samples)
            let distanceKm: Float = {
                if let odoDelta, odoDelta > 0, odoDelta <= 2000 { return Float(odoDelta) }
                if snapshot.gpsDistanceKm > 0 { return max(Float(snapshot.gpsDistanceKm), sampleDist) }
                return sampleDist
            }()

            let ambientAvg: Float? = {
                let temps = samples.compactMap(\.ambientTempC)
                guard !temps.isEmpty else { return nil }
                return Float(temps.reduce(0, +)) / Float(temps.count)
            }()

            // SOC pair
            let socPair: (Float, Float)? = {
                if let start = snapshot.tripStartSocDisplay, let end = telemetry.socDisplay {
                    return (start, end)
                }
                if let start = snapshot.tripStartSocBms, let end = telemetry.socBms {
                    return (start, end)
                }
                return nil
            }()

            let startSoc = socPair?.0 ?? trip.startSoc
            let endSoc = socPair?.1 ?? samples.compactMap(\.soc).last
            let socDelta = socPair.map { $0.0 - $0.1 } ?? 0
            let sampleAnalytics = analyzeDrive(samples: samples)

            // Energy calculation
            let integratedKwh = snapshot.netEnergyConsumedKwh > 0 ? Float(snapshot.netEnergyConsumedKwh) :
                (sampleAnalytics.netConsumedKwh > 0 ? Float(sampleAnalytics.netConsumedKwh) :
                    (sampleAnalytics.grossConsumedKwh > 0 ? Float(sampleAnalytics.grossConsumedKwh) : nil))
            let socEnergyKwh: Float? = socDelta > 0 ? (socDelta / 100 * usableKwh) : nil

            var energyKwh: Float = {
                if socDelta >= socDeltaMinTrusted, let e = socEnergyKwh { return e }
                if let e = integratedKwh { return e }
                if let e = socEnergyKwh { return e }
                return 0
            }()

            // Fallback: estimate from distance if energy still 0
            if energyKwh <= 0 && distanceKm >= 0.1 {
                energyKwh = max(distanceKm * 0.16, 0.01)
            }

            // Discard trips where vehicle didn't meaningfully move
            if distanceKm < 0.1 {
                let tripId = snapshot.tripId
                try modelContext.delete(model: SampleEntity.self, where: #Predicate { $0.tripId == tripId })
                modelContext.delete(trip)
                try modelContext.save()
                return false
            }

            trip.endTime = endTime
            trip.startSoc = startSoc
            trip.endSoc = endSoc
            trip.distanceKm = distanceKm
            trip.energyUsedKwh = energyKwh
            trip.avgConsumptionKwhPer100km = distanceKm > 0.1 ? (energyKwh / distanceKm * 100) : nil
            trip.ambientTempAvgC = ambientAvg
            try modelContext.save()

            try downsample(tripId: snapshot.tripId, samples: samples)
            return true
        }

        guard finalized else { return }

        // Enforce retention window
        let isPro = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            var cancellable: AnyCancellable?
            cancellable = entitlement.isPro
                .prefix(1)
                .sink { value in
                    continuation.resume(returning: value)
                    _ = cancellable
                }
        }
        try await MainActor.run {
            try purge(isPro: isPro)
        }
    }

    // MARK: - Private: Downsampling & Purge

    /// Keep one sample per 10 s once the trip is history.
    private func downsample(tripId: String, samples: [SampleEntity]) throws {
        guard samples.count >= 20 else { return }
        var kept: [SampleEntity] = []
        var lastKeptAt: Date = Date(timeIntervalSince1970: 0)

        for sample in samples {
            if sample.timestamp.timeIntervalSince(lastKeptAt) >= 10 {
                let copy = SampleEntity(
                    tripId: sample.tripId,
                    timestamp: sample.timestamp,
                    soc: sample.soc,
                    powerKw: sample.powerKw,
                    speedKph: sample.speedKph,
                    lat: sample.lat,
                    lon: sample.lon,
                    elevationM: sample.elevationM,
                    ambientTempC: sample.ambientTempC,
                    packTempC: sample.packTempC
                )
                kept.append(copy)
                lastKeptAt = sample.timestamp
            }
        }

        // Delete old samples
        try modelContext.delete(model: SampleEntity.self, where: #Predicate { $0.tripId == tripId })
        for k in kept { modelContext.insert(k) }
        try modelContext.save()
    }

    public func purge(isPro: Bool) throws {
        let retentionDays: Double = isPro ? 365 : 90
        let cutoff = clock().addingTimeInterval(-retentionDays * 24 * 60 * 60)

        // Identify expired trips first so we also delete any samples belonging to them
        // (including samples recorded after cutoff on a trip that started before cutoff).
        let tripDescriptor = FetchDescriptor<TripEntity>(predicate: #Predicate { $0.startTime < cutoff })
        let expiredTrips = try modelContext.fetch(tripDescriptor)
        let expiredTripIds = Set(expiredTrips.map(\.id))

        for tripId in expiredTripIds {
            try modelContext.delete(model: SampleEntity.self, where: #Predicate { $0.tripId == tripId })
        }

        // Purge any remaining old/orphan samples
        try modelContext.delete(model: SampleEntity.self, where: #Predicate { $0.timestamp < cutoff })

        // Purge trips
        try modelContext.delete(model: TripEntity.self, where: #Predicate { $0.startTime < cutoff })
        // Charge sessions are intentionally never purged.

        try modelContext.save()
    }

    /// Closes trips left open by a killed process.
    ///
    /// `startTrip` persists a trip immediately with provisional values, and only
    /// `endTrip` (driven by telemetry frames or the supervisor) finalizes it. If the
    /// OS kills the process mid-drive, the row survives with `endTime == nil` — shown
    /// as "In progress" forever. Called on launch and app resume, this gives each such
    /// trip an end time (the last sample's timestamp, or `now` when nothing was
    /// flushed) so the list and summaries stay honest. It never touches the in-memory
    /// active trip, which the running session finalizes itself.
    public func finalizeOrphanedTrips(now: Date = Date()) throws {
        let currentActiveTripId = stateLock.withLock { activeTripId }
        let descriptor = FetchDescriptor<TripEntity>(
            predicate: #Predicate { $0.endTime == nil }
        )
        let open = try modelContext.fetch(descriptor)
        guard !open.isEmpty else { return }

        var modified = false
        for trip in open {
            if trip.id == currentActiveTripId { continue }
            // Last flushed sample gives the most honest end time; without one, the
            // trip started but nothing was logged, so now is the best available.
            // (The id is captured as a plain value — a keypath-to-keypath
            // comparison inside #Predicate fails to type-check on Swift 6.3.)
            let tripId = trip.id
            let sampleDescriptor = FetchDescriptor<SampleEntity>(
                predicate: #Predicate { $0.tripId == tripId },
                sortBy: [SortDescriptor(\.timestamp, order: .reverse)]
            )
            let lastSample = try modelContext.fetch(sampleDescriptor).first
            trip.endTime = lastSample?.timestamp ?? now
            modified = true
        }
        if modified {
            try modelContext.save()
        }
    }

    // MARK: - Export

    public func exportCsv(samples: [SampleEntity]) -> String {
        var csv = "timestamp,soc,power_kw,speed_kph,lat,lon,ambient_c,pack_temp_c\n"
        let formatter = ISO8601DateFormatter()
        for s in samples {
            let ts = formatter.string(from: s.timestamp)
            csv += "\(ts),\(s.soc?.description ?? ""),\(s.powerKw?.description ?? ""),\(s.speedKph?.description ?? ""),"
            csv += "\(s.lat?.description ?? ""),\(s.lon?.description ?? ""),\(s.ambientTempC?.description ?? ""),\(s.packTempC?.description ?? "")\n"
        }
        return csv
    }

    public func exportGpx(samples: [SampleEntity]) -> String {
        var gpx = """
            <?xml version="1.0" encoding="UTF-8"?>
            <gpx version="1.1" creator="Ioniq 5 Telemetry" xmlns="http://www.topografix.com/GPX/1/1">
              <trk><name>Trip</name><trkseg>

            """
        let formatter = ISO8601DateFormatter()
        for s in samples {
            guard let lat = s.lat, let lon = s.lon else { continue }
            let ts = formatter.string(from: s.timestamp)
            gpx += "      <trkpt lat=\"\(lat)\" lon=\"\(lon)\"><time>\(ts)</time></trkpt>\n"
        }
        gpx += """
              </trkseg></trk>
            </gpx>
            """
        return gpx
    }

    // MARK: - Private: Distance & Math

    /// Great-circle distance between two coordinates, in kilometres.
    private func haversineKm(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6371.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let rawA = sin(dLat / 2) * sin(dLat / 2) +
            cos(lat1 * .pi / 180.0) * cos(lat2 * .pi / 180.0) *
            sin(dLon / 2) * sin(dLon / 2)
        let a = min(max(rawA, 0.0), 1.0)
        return r * 2 * atan2(sqrt(a), sqrt(1 - a))
    }

    private func estimateDistanceKm(samples: [SampleEntity]) -> Float {
        var haversineSum = 0.0
        var prevLat: Double?
        var prevLon: Double?

        for sample in samples {
            guard let lat = sample.lat, let lon = sample.lon else { continue }
            if let pLat = prevLat, let pLon = prevLon {
                let d = haversineKm(lat1: pLat, lon1: pLon, lat2: lat, lon2: lon)
                if d >= 0.001 && d <= 0.5 {
                    haversineSum += d
                }
            }
            prevLat = lat
            prevLon = lon
        }
        if haversineSum > 0 { return Float(haversineSum) }

        // Fallback: speed × time
        guard samples.count >= 2 else { return 0 }
        var speedSum = 0.0
        for i in 1..<samples.count {
            let dt = samples[i].timestamp.timeIntervalSince(samples[i - 1].timestamp) / 3600.0
            guard dt > 0 && dt <= 60.0 / 3600.0 else { continue }
            guard let v = samples[i].speedKph else { continue }
            speedSum += Double(v) * dt
        }
        return Float(speedSum)
    }

    private func median(_ values: [Float]) -> Float {
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) / 2
        }
        return sorted[mid]
    }

    // MARK: - Private: Charge Session

    private enum ChargePersistAction {
        case none
        case insert(
            id: String, startTime: Date, startSoc: Float, peakPowerKw: Float,
            avgPowerKw: Float, chargeType: String, packTempStartC: Float?
        )
        case update(
            id: String, endTime: Date, startSoc: Float, endSoc: Float?,
            energyAddedKwh: Float, peakPowerKw: Float, avgPowerKw: Float,
            chargeType: String, packTempStartC: Float?
        )
        case delete(id: String)
    }

    private func updateChargeSession(telemetry: VehicleTelemetry, now: Date, inVehicle: Bool) {
        let isCharging = telemetry.isCharging || telemetry.chargeType == .ac || telemetry.chargeType == .dc
        let currentPowerKw = telemetry.powerKw.map { abs($0) } ?? 0
        let speed = telemetry.speedKph
        let stationary = speed == nil || speed! <= 3

        let action: ChargePersistAction = stateLock.withLock {
            if isCharging && currentPowerKw > 0.1 && stationary && !inVehicle {
                if activeChargeSessionId == nil {
                    let sessionId = UUID().uuidString
                    activeChargeSessionId = sessionId
                    chargeStartTime = now
                    chargeStartSoc = telemetry.socDisplay ?? telemetry.socBms ?? 0
                    chargePeakPowerKw = currentPowerKw
                    chargeEnergyAddedKwh = 0
                    chargePackTempStartC = telemetry.moduleTempsC.max().map { Float($0) }
                    chargePowerSamplesCount = 1
                    chargePowerSum = Double(currentPowerKw)
                    lastChargeTimestamp = now
                    lastChargePersistAt = now
                    chargeType = telemetry.chargeType?.rawValue ?? (currentPowerKw > 22 ? "DC" : "AC")

                    return .insert(
                        id: sessionId,
                        startTime: chargeStartTime,
                        startSoc: chargeStartSoc,
                        peakPowerKw: chargePeakPowerKw,
                        avgPowerKw: currentPowerKw,
                        chargeType: chargeType,
                        packTempStartC: chargePackTempStartC
                    )
                } else {
                    let dtHours: Double
                    if lastChargeTimestamp.timeIntervalSince1970 > 0 {
                        dtHours = max(now.timeIntervalSince(lastChargeTimestamp), 0) / 3600.0
                    } else {
                        dtHours = 0
                    }

                    if dtHours > 0 && dtHours < 0.1 {
                        chargeEnergyAddedKwh += Double(currentPowerKw) * dtHours
                    }
                    lastChargeTimestamp = now

                    if currentPowerKw > chargePeakPowerKw {
                        chargePeakPowerKw = currentPowerKw
                    }
                    chargePowerSamplesCount += 1
                    chargePowerSum += Double(currentPowerKw)

                    guard let sid = activeChargeSessionId,
                          now.timeIntervalSince(lastChargePersistAt) >= chargePersistInterval
                    else { return .none }
                    lastChargePersistAt = now

                    let currentSoc = telemetry.socDisplay ?? telemetry.socBms
                    let avgPower = Float(chargePowerSum / Double(chargePowerSamplesCount))
                    return .update(
                        id: sid,
                        endTime: now,
                        startSoc: chargeStartSoc,
                        endSoc: currentSoc,
                        energyAddedKwh: Float(chargeEnergyAddedKwh),
                        peakPowerKw: chargePeakPowerKw,
                        avgPowerKw: avgPower,
                        chargeType: chargeType,
                        packTempStartC: chargePackTempStartC
                    )
                }
            } else if let sid = activeChargeSessionId {
                let energy = chargeEnergyAddedKwh
                let startSoc = chargeStartSoc
                let peak = chargePeakPowerKw
                let avgPower = chargePowerSamplesCount > 0
                    ? Float(chargePowerSum / Double(chargePowerSamplesCount))
                    : chargePeakPowerKw
                let type = chargeType
                let packTemp = chargePackTempStartC

                activeChargeSessionId = nil
                lastChargeTimestamp = Date(timeIntervalSince1970: 0)
                lastChargePersistAt = Date(timeIntervalSince1970: 0)

                if energy < 1.0 {
                    return .delete(id: sid)
                }

                let currentSoc = telemetry.socDisplay ?? telemetry.socBms
                return .update(
                    id: sid,
                    endTime: now,
                    startSoc: startSoc,
                    endSoc: currentSoc,
                    energyAddedKwh: Float(energy),
                    peakPowerKw: peak,
                    avgPowerKw: avgPower,
                    chargeType: type,
                    packTempStartC: packTemp
                )
            }
            return .none
        }

        switch action {
        case .none:
            break
        case let .insert(id, startTime, startSoc, peakPowerKw, avgPowerKw, chargeType, packTempStartC):
            let session = ChargeSessionEntity(
                id: id,
                startTime: startTime,
                startSoc: startSoc,
                peakPowerKw: peakPowerKw,
                avgPowerKw: avgPowerKw,
                chargeType: chargeType,
                packTempStartC: packTempStartC
            )
            modelContext.insert(session)
            do {
                try modelContext.save()
            } catch {
                log.error("[TripLog] failed to save new charge session '\(id)': \(error)")
            }
        case let .update(id, endTime, startSoc, endSoc, energyAddedKwh, peakPowerKw, avgPowerKw, chargeType, packTempStartC):
            do {
                let desc = FetchDescriptor<ChargeSessionEntity>(predicate: #Predicate { $0.id == id })
                if let existing = try modelContext.fetch(desc).first {
                    existing.endTime = endTime
                    existing.startSoc = startSoc
                    existing.endSoc = endSoc
                    existing.energyAddedKwh = energyAddedKwh
                    existing.peakPowerKw = peakPowerKw
                    existing.avgPowerKw = avgPowerKw
                    existing.chargeType = chargeType
                    existing.packTempStartC = packTempStartC
                    try modelContext.save()
                }
            } catch {
                log.error("[TripLog] failed to update charge session '\(id)': \(error)")
            }
        case .delete(let id):
            do {
                let desc = FetchDescriptor<ChargeSessionEntity>(predicate: #Predicate { $0.id == id })
                if let entity = try modelContext.fetch(desc).first {
                    modelContext.delete(entity)
                    try modelContext.save()
                }
            } catch {
                log.error("[TripLog] failed to delete negligible charge session '\(id)': \(error)")
            }
        }
    }
}
