import Combine
import CoreDomain
import Foundation
import SwiftData
import Testing
@testable import CorePersistence

// MARK: - Mock

private final class MockEntitlement: EntitlementRepository, @unchecked Sendable {
    private let subject = CurrentValueSubject<Bool, Never>(true)
    var isPro: AnyPublisher<Bool, Never> { subject.eraseToAnyPublisher() }
    func setPro(_ isPro: Bool, token: String?) async { subject.send(isPro) }
    func refreshEntitlements() async -> Bool { subject.value }
}

// MARK: - Suite

@Suite("TripLogRepository")
struct TripLogRepositoryTests {

    /// In-memory ModelContainer registered with all entity types.
    private func makeContainer() -> ModelContainer {
        let schema = Schema([
            TripEntity.self,
            SampleEntity.self,
            ChargeSessionEntity.self,
            SavedTripEntity.self,
            SavedPlaceEntity.self,
        ])
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try! ModelContainer(for: schema, configurations: config)
    }

    private func makeRepository() -> (TripLogRepository, ModelContext) {
        let container = makeContainer()
        let context = ModelContext(container)
        let repo = TripLogRepository(
            modelContext: context,
            entitlement: MockEntitlement(),
            preferencesRepository: MockPreferencesRepository()
        )
        return (repo, context)
    }

    @Test("undo restores the deleted trip's samples with it")
    func undoRestoresSamples() throws {
        let (repo, context) = makeRepository()

        let trip = TripEntity(
            id: "t1", startTime: Date(timeIntervalSince1970: 1000),
            distanceKm: 42, energyUsedKwh: 8
        )
        context.insert(trip)
        let sample = SampleEntity(
            tripId: "t1", timestamp: Date(timeIntervalSince1970: 1010),
            soc: 80, powerKw: -20, speedKph: 90, lat: 3.139, lon: 101.6869
        )
        context.insert(sample)
        try context.save()

        try repo.deleteTrip(id: "t1")
        // The trip and its samples are gone from the store.
        #expect(try context.fetch(FetchDescriptor<TripEntity>()).isEmpty)
        #expect(try context.fetch(FetchDescriptor<SampleEntity>()).isEmpty)

        try repo.restoreTrip(trip)
        #expect(try context.fetch(FetchDescriptor<TripEntity>()).count == 1)
        let restored = try context.fetch(
            FetchDescriptor<SampleEntity>(predicate: #Predicate { $0.tripId == "t1" })
        )
        #expect(restored.count == 1)
        #expect(restored.first?.soc == 80)
        #expect(restored.first?.lat == 3.139)
    }

    @Test("net elevation is the last minus first GPS altitude, in time order")
    func netElevationFromSamples() throws {
        let (repo, context) = makeRepository()

        let trip = TripEntity(
            id: "climb",
            startTime: Date(timeIntervalSince1970: 1000),
            distanceKm: 10,
            energyUsedKwh: 2
        )
        context.insert(trip)
        // Inserted out of time order on purpose — the helper must sort by
        // timestamp before subtracting.
        context.insert(SampleEntity(
            tripId: "climb",
            timestamp: Date(timeIntervalSince1970: 1002),
            speedKph: 90,
            elevationM: 350
        ))
        context.insert(SampleEntity(
            tripId: "climb",
            timestamp: Date(timeIntervalSince1970: 1001),
            speedKph: 90,
            elevationM: 100
        ))
        try context.save()

        #expect(try repo.netElevationGainM(tripId: "climb") == 250)
        #expect(try repo.netElevationGainM(tripId: "no-such-trip") == nil)
    }

    @Test("trips(since:) returns only trips started at or after the cutoff, newest first")
    func tripsSinceFiltersOldTrips() throws {
        let (repo, context) = makeRepository()

        // Three trips a day apart; the cutoff sits between the middle and newest.
        let old = Date(timeIntervalSince1970: 1_000)
        let middle = old.addingTimeInterval(24 * 3600)
        let newest = middle.addingTimeInterval(24 * 3600)
        for (id, start) in [("old", old), ("middle", middle), ("newest", newest)] {
            context.insert(TripEntity(id: id, startTime: start, distanceKm: 10, energyUsedKwh: 2))
        }
        try context.save()

        let cutoff = middle.addingTimeInterval(12 * 3600)
        let result = try repo.trips(since: cutoff)

        #expect(result.map(\.id) == ["newest"])
    }

    @Test("trips(limit:) returns only the N most recent trips")
    func tripsLimitCapsResult() throws {
        let (repo, context) = makeRepository()

        for i in 0..<5 {
            let start = Date(timeIntervalSince1970: 1_000 + Double(i) * 3600)
            context.insert(TripEntity(id: "t\(i)", startTime: start, distanceKm: 10, energyUsedKwh: 2))
        }
        try context.save()

        let result = try repo.trips(limit: 2)

        // Newest two, newest first.
        #expect(result.map(\.id) == ["t4", "t3"])
    }

    @Test("trips() with no arguments still returns the full history")
    func tripsUnparameterizedReturnsAll() throws {
        let (repo, context) = makeRepository()

        for i in 0..<3 {
            let start = Date(timeIntervalSince1970: 1_000 + Double(i) * 3600)
            context.insert(TripEntity(id: "t\(i)", startTime: start, distanceKm: 10, energyUsedKwh: 2))
        }
        try context.save()

        #expect(try repo.trips().count == 3)
    }

    @Test("net elevation is nil when samples carry no GPS altitude")
    func netElevationNilWithoutAltitude() throws {
        let (repo, context) = makeRepository()

        let trip = TripEntity(
            id: "flat",
            startTime: Date(timeIntervalSince1970: 1000),
            distanceKm: 10,
            energyUsedKwh: 2
        )
        context.insert(trip)
        context.insert(SampleEntity(
            tripId: "flat",
            timestamp: Date(timeIntervalSince1970: 1001),
            speedKph: 90
        ))
        try context.save()

        #expect(try repo.netElevationGainM(tripId: "flat") == nil)
    }

    @Test("analyzeDrive handles empty and single-sample arrays without crashing")
    func analyzeDriveEmptyAndSingleSample() {
        let empty = analyzeDrive(samples: [])
        #expect(!empty.hasData)
        #expect(empty.grossConsumedKwh == 0)
        #expect(empty.regenKwh == 0)

        let single = analyzeDrive(samples: [
            SampleEntity(tripId: "t", timestamp: Date(timeIntervalSince1970: 1000), powerKw: -20)
        ])
        #expect(!single.hasData)
    }

    @Test("endTrip handles empty samples without crashing")
    func endTripEmptySamplesDoesNotCrash() async throws {
        let (repo, _) = makeRepository()
        let t = VehicleTelemetry(socDisplay: 80)
        try repo.startTrip(telemetry: t)
        try await repo.endTrip(telemetry: t)
        #expect(try repo.trips().isEmpty)
    }

    @Test("finalizeOrphanedTrips skips the active trip while closing orphaned ones")
    func finalizeOrphanedTripsSkipsActiveTrip() throws {
        let (repo, context) = makeRepository()
        let orphan = TripEntity(id: "orphan-1", startTime: Date(timeIntervalSince1970: 500))
        context.insert(orphan)
        try context.save()

        try repo.startTrip(telemetry: VehicleTelemetry(socDisplay: 75))
        try repo.finalizeOrphanedTrips(now: Date(timeIntervalSince1970: 2000))

        let all = try repo.trips()
        let closedOrphan = all.first { $0.id == "orphan-1" }
        let activeTrip = all.first { $0.id != "orphan-1" }
        #expect(closedOrphan?.endTime == Date(timeIntervalSince1970: 2000))
        #expect(activeTrip?.endTime == nil)
    }

    @Test("GPS tunnel jump updates lastLat/lastLon so distance continues accumulating")
    func gpsTunnelJumpResumesDistance() async throws {
        let (repo, _) = makeRepository()
        var current = Date(timeIntervalSince1970: 10_000)
        repo.clock = { current }

        try repo.startTrip(telemetry: VehicleTelemetry(socDisplay: 80))
        // Start point
        try repo.onTelemetry(telemetry: VehicleTelemetry(socDisplay: 80, speedKph: 60), lat: 3.000, lon: 101.000, elevationM: 120)
        // Tunnel jump > 500m (~1.1 km)
        current = current.addingTimeInterval(2)
        try repo.onTelemetry(telemetry: VehicleTelemetry(socDisplay: 79, speedKph: 60), lat: 3.010, lon: 101.000, elevationM: 130)
        // Normal steps after tunnel (~220m each)
        current = current.addingTimeInterval(2)
        try repo.onTelemetry(telemetry: VehicleTelemetry(socDisplay: 79, speedKph: 60), lat: 3.012, lon: 101.000, elevationM: 145)
        current = current.addingTimeInterval(2)
        try repo.onTelemetry(telemetry: VehicleTelemetry(socDisplay: 78, speedKph: 60), lat: 3.014, lon: 101.000, elevationM: 160)

        try await repo.endTrip(telemetry: VehicleTelemetry(socDisplay: 78))

        let finished = try #require(try repo.trips().first)
        #expect(finished.distanceKm > 0.4)
        let gain = try repo.netElevationGainM(tripId: finished.id)
        #expect(gain == 40)
    }

    @Test("exportGpx includes a newline after trkseg")
    func exportGpxHasNewlineAfterTrkseg() {
        let (repo, _) = makeRepository()
        let sample = SampleEntity(
            tripId: "gpx-1",
            timestamp: Date(timeIntervalSince1970: 1_700_000_000),
            lat: 3.139,
            lon: 101.6869
        )
        let gpx = repo.exportGpx(samples: [sample])
        #expect(gpx.contains("<trkseg>\n      <trkpt"))
    }

    @Test("purge deletes samples of purged trips even if sample timestamp is newer than cutoff")
    func purgeDeletesSamplesForPurgedTripIds() throws {
        let (repo, context) = makeRepository()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        repo.clock = { now }

        let oldStart = now.addingTimeInterval(-91 * 24 * 3600)
        let newerSampleTime = now.addingTimeInterval(-89 * 24 * 3600)
        context.insert(TripEntity(id: "old-trip", startTime: oldStart, distanceKm: 10, energyUsedKwh: 2))
        context.insert(SampleEntity(tripId: "old-trip", timestamp: newerSampleTime, soc: 70))
        context.insert(TripEntity(id: "fresh-trip", startTime: now.addingTimeInterval(-5 * 24 * 3600), distanceKm: 10, energyUsedKwh: 2))
        context.insert(SampleEntity(tripId: "fresh-trip", timestamp: now.addingTimeInterval(-5 * 24 * 3600), soc: 80))
        try context.save()

        try repo.purge(isPro: false)

        #expect(try repo.trips().map(\.id) == ["fresh-trip"])
        let remainingSamples = try context.fetch(FetchDescriptor<SampleEntity>())
        #expect(remainingSamples.map(\.tripId) == ["fresh-trip"])
    }
}

@Suite("SavedPlaceRepository & SavedTripRepository upsert")
struct SavedItemsUpsertTests {

    private func makeContainer() -> ModelContainer {
        let schema = Schema([SavedPlaceEntity.self, SavedTripEntity.self])
        return try! ModelContainer(for: schema, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
    }

    @Test("SavedPlaceRepository updates matching row in place without duplicating")
    func savedPlaceUpsertUpdatesInPlace() throws {
        let context = ModelContext(makeContainer())
        let repo = SavedPlaceRepository(modelContext: context)

        let id1 = try repo.savePlace(name: "Home", lat: 3.139, lon: 101.6869, category: "HOME")
        let id2 = try repo.savePlace(name: "Home Updated", lat: 3.13901, lon: 101.68691, category: "HOME", id: "different-id")

        #expect(id1 == id2)
        let all = try repo.all()
        #expect(all.count == 1)
        #expect(all.first?.name == "Home Updated")
    }

    @Test("SavedTripRepository includes waypoints in route matching and updates in place")
    func savedTripIncludesWaypointsInRouteMatch() throws {
        let context = ModelContext(makeContainer())
        let repo = SavedTripRepository(modelContext: context)

        let origin = SavedPlaceDef(name: "KL", lat: 3.139, lon: 101.6869)
        let dest = SavedPlaceDef(name: "Penang", lat: 5.4141, lon: 100.3288)
        let wpA = SavedPlaceDef(name: "Ipoh", lat: 4.5975, lon: 101.0901)
        let wpB = SavedPlaceDef(name: "Taiping", lat: 4.8500, lon: 100.7333)

        let idDirect = try repo.save(
            name: "KL to Penang Direct",
            def: SavedTripDef(origin: origin, destination: dest, waypoints: [])
        )
        let idViaIpoh = try repo.save(
            name: "KL to Penang via Ipoh",
            def: SavedTripDef(origin: origin, destination: dest, waypoints: [wpA])
        )
        let idViaTaiping = try repo.save(
            name: "KL to Penang via Taiping",
            def: SavedTripDef(origin: origin, destination: dest, waypoints: [wpB])
        )
        // Updating the same route (same origin, dest, waypoints) updates in place
        let idViaIpohUpdated = try repo.save(
            name: "KL to Penang Ipoh Stop",
            def: SavedTripDef(origin: origin, destination: dest, waypoints: [wpA])
        )

        #expect(idDirect != idViaIpoh)
        #expect(idViaIpoh != idViaTaiping)
        #expect(idViaIpohUpdated == idViaIpoh)
        #expect(try repo.all().count == 3)
    }
}
