import Combine
import CoreDomain
import Foundation
import SwiftData
import Testing
@testable import CorePersistence

/// Covers the source-switch contract: switching providers must take effect
/// immediately, without mixing rows from the previous provider.
@Suite("ChargerRepository", .serialized)
struct ChargerRepositoryTests {

    final class StubProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var requestCount = 0
        nonisolated(unsafe) static var statusCode = 200
        nonisolated(unsafe) static var lastRequest: URLRequest?
        nonisolated(unsafe) static var responseBody = Data("[]".utf8)

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}

        override func startLoading() {
            Self.requestCount += 1
            Self.lastRequest = request
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: Self.statusCode,
                httpVersion: "HTTP/1.1",
                headerFields: nil
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.responseBody)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeContainer() -> ModelContainer {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        return try! ModelContainer(for: Schema([ChargerEntity.self]), configurations: config)
    }

    private func entity(
        id: String,
        name: String,
        lat: Double = 4.2,
        lon: Double = 101.1,
        cachedAt: Date = Date()
    ) -> ChargerEntity {
        ChargerEntity(
            id: id,
            name: name,
            lat: lat,
            lon: lon,
            geohash: Geohash.encode(lat: lat, lon: lon, precision: 6),
            maxPowerKw: 150,
            connectorsJson: "[]",
            isOperational: true,
            cachedAt: cachedAt
        )
    }

    private func ocmResponse(id: Int, title: String) -> Data {
        Data("""
        [
          {
            "ID": \(id),
            "AddressInfo": { "Title": "\(title)", "Latitude": 4.2, "Longitude": 101.1, "Town": "Tapah" },
            "Connections": [ { "ConnectionTypeID": 33, "PowerKW": 150.0, "Quantity": 2 } ],
            "OperatorInfo": { "Title": "Petronas" },
            "StatusType": { "IsOperational": true }
          }
        ]
        """.utf8)
    }

    private let center = LatLon(lat: 4.2, lon: 101.1)

    @Test("a failed refresh after a source switch does not show the old source's rows")
    func failedRefreshDoesNotMixSources() async throws {
        StubProtocol.requestCount = 0
        let context = ModelContext(makeContainer())
        context.insert(entity(id: "ocm-1", name: "Petronas Tapah"))
        try context.save()

        // Switching to Google Places without a key: the refresh throws before
        // any network call, so the stub stays untouched.
        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "k" },
            source: { .googlePlaces },
            googleApiKey: { "" },
            session: makeSession()
        )
        var servingCached = false
        let cancellable = repo.servingCachedData.sink { servingCached = $0 }
        defer { cancellable.cancel() }

        var didThrow = false
        do {
            _ = try await repo.chargersNear(center: center)
        } catch {
            didThrow = true
        }
        #expect(didThrow)
        #expect(servingCached, "the UI must warn that it's serving cached data")
        #expect(StubProtocol.requestCount == 0)
    }

    @Test("Google nearby search uses Android's 10 km circle and keeps connector-unknown stations")
    func googleNearbyMatchesAndroidPolicy() async throws {
        StubProtocol.requestCount = 0
        StubProtocol.responseBody = Data(#"""
        {
          "places": [
            {
              "id": "places/unknown-connectors",
              "displayName": { "text": "Unknown Connector Station" },
              "location": { "latitude": 4.2, "longitude": 101.1 },
              "evChargeOptions": { "connectorAggregation": [] }
            }
          ]
        }
        """#.utf8)

        let context = ModelContext(makeContainer())
        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "ocm-key" },
            source: { .googlePlaces },
            googleApiKey: { "google-key" },
            session: makeSession()
        )

        let chargers = try await repo.chargersNearby(center: center)

        #expect(chargers.count == 1)
        #expect(chargers.first?.connectors.isEmpty == true)
        #expect(StubProtocol.requestCount == 4, "the 20 km x 20 km box should use Android's four 10 km tiles")
    }

    @Test("a successful refresh returns the new source's chargers")
    func successfulRefreshReturnsNewSourceRows() async throws {
        StubProtocol.requestCount = 0
        StubProtocol.responseBody = ocmResponse(id: 1, title: "Petronas Tapah")
        let context = ModelContext(makeContainer())

        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "ocm-key" },
            source: { .openChargeMap },
            session: makeSession()
        )

        let chargers = try await repo.chargersNear(center: center)

        #expect(chargers.map(\.id) == ["ocm-1"])
        #expect(chargers.first?.name == "Petronas Tapah")
        #expect(StubProtocol.requestCount == 1)
    }

    @Test("a successful refresh removes same-source rows no longer returned")
    func refreshReplacesStaleRowsInArea() async throws {
        StubProtocol.requestCount = 0
        StubProtocol.responseBody = ocmResponse(id: 4, title: "Current OCM Result")
        let context = ModelContext(makeContainer())
        context.insert(entity(
            id: "ocm-old",
            name: "Removed OCM Row",
            cachedAt: Date(timeIntervalSinceNow: -8 * 24 * 60 * 60)
        ))
        try context.save()

        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "ocm-key" },
            source: { .openChargeMap },
            session: makeSession()
        )

        let chargers = try await repo.chargersNearby(center: center)

        #expect(chargers.map(\.id) == ["ocm-4"])
        #expect(StubProtocol.requestCount == 1)
    }

    @Test("an explicit nearby search refreshes even a fresh cached area")
    func nearbyForceRefreshesFreshRows() async throws {
        StubProtocol.requestCount = 0
        StubProtocol.responseBody = ocmResponse(id: 5, title: "Explicit Refresh Result")
        let context = ModelContext(makeContainer())
        context.insert(entity(id: "ocm-cached", name: "Cached OCM Row"))
        try context.save()

        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "ocm-key" },
            source: { .openChargeMap },
            session: makeSession()
        )

        let chargers = try await repo.chargersNearby(center: center, forceRefresh: true)

        #expect(chargers.map(\.id) == ["ocm-5"])
        #expect(StubProtocol.requestCount == 1)
    }

    @Test("an old row makes the whole source area stale, matching Android")
    func oldestRowControlsFreshness() async throws {
        StubProtocol.requestCount = 0
        StubProtocol.responseBody = ocmResponse(id: 3, title: "Fresh OCM Result")
        let context = ModelContext(makeContainer())
        context.insert(entity(
            id: "ocm-old",
            name: "Old OCM Row",
            cachedAt: Date(timeIntervalSinceNow: -8 * 24 * 60 * 60)
        ))
        context.insert(entity(id: "ocm-fresh", name: "Fresh Cached Row"))
        try context.save()

        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "ocm-key" },
            source: { .openChargeMap },
            session: makeSession()
        )

        _ = try await repo.chargersNearby(center: center)

        #expect(StubProtocol.requestCount == 1)
    }

    @Test("rows from another source are hidden once the current source has fresh data")
    func hidesOtherSources() async throws {
        StubProtocol.requestCount = 0
        let context = ModelContext(makeContainer())
        context.insert(entity(id: "ocm-1", name: "Petronas Tapah"))
        context.insert(entity(id: "apple-wxyz", name: "EV Charger"))
        try context.save()

        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "ocm-key" },
            source: { .openChargeMap },
            session: makeSession()
        )

        let chargers = try await repo.chargersNear(center: center)

        #expect(chargers.map(\.id) == ["ocm-1"], "Apple Maps leftovers must not mix into OCM results")
        #expect(StubProtocol.requestCount == 0, "fresh OCM rows should not trigger a refetch")
    }

    @Test("noteSourceChanged forces a refetch even when rows look fresh")
    func sourceChangeForcesRefresh() async throws {
        StubProtocol.requestCount = 0
        StubProtocol.responseBody = ocmResponse(id: 2, title: "Petronas Bidor")
        let context = ModelContext(makeContainer())
        context.insert(entity(id: "ocm-1", name: "Petronas Tapah"))
        try context.save()

        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "ocm-key" },
            source: { .openChargeMap },
            session: makeSession()
        )
        repo.noteSourceChanged()

        let chargers = try await repo.chargersNear(center: center)

        #expect(StubProtocol.requestCount == 1, "a source switch must re-fetch from the new provider")
        #expect(chargers.map(\.id).contains("ocm-2"))
    }

    @Test("OCM sends API key in X-API-Key header rather than query string")
    func ocmSendsApiKeyInHeader() async throws {
        StubProtocol.requestCount = 0
        StubProtocol.statusCode = 200
        StubProtocol.lastRequest = nil
        StubProtocol.responseBody = ocmResponse(id: 9, title: "Header Test")
        let context = ModelContext(makeContainer())
        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "  secret-ocm-key\n" },
            source: { .openChargeMap },
            session: makeSession()
        )

        _ = try await repo.chargersNear(center: center)

        let req = try #require(StubProtocol.lastRequest)
        #expect(req.value(forHTTPHeaderField: "X-API-Key") == "secret-ocm-key")
        #expect(!(req.url?.absoluteString.contains("secret-ocm-key") ?? false))
    }

    @Test("Google Places stops tiling immediately on 403/429")
    func googlePlacesStopsOnQuotaOrAuthError() async throws {
        StubProtocol.requestCount = 0
        StubProtocol.statusCode = 429
        StubProtocol.responseBody = Data("{}".utf8)
        defer { StubProtocol.statusCode = 200 }

        let context = ModelContext(makeContainer())
        let repo = ChargerRepository(
            modelContext: context,
            apiKey: { "ocm-key" },
            source: { .googlePlaces },
            googleApiKey: { "google-key" },
            session: makeSession()
        )

        var didThrow = false
        do {
            _ = try await repo.chargersNearby(center: center)
        } catch {
            didThrow = true
        }
        #expect(didThrow)
        #expect(StubProtocol.requestCount == 1)
    }

    @Test("parsePricePerKwh handles commas, mixed free parking text, and parking+charging rates")
    func parsePricePerKwhEdgeCases() {
        let context = ModelContext(makeContainer())
        let repo = ChargerRepository(modelContext: context, apiKey: { "" })

        #expect(repo.parsePricePerKwh("€0,45/kWh") == 0.45)
        #expect(repo.parsePricePerKwh("Free parking, £0.50/kWh") == 0.50)
        #expect(repo.parsePricePerKwh("Parking $2.00/hr, Charging $0.35/kWh") == 0.35)
        #expect(repo.parsePricePerKwh("£1.00 connection fee + £0.45/kWh") == 0.45)
        #expect(repo.parsePricePerKwh("Free") == 0)
        #expect(repo.parsePricePerKwh(nil) == nil)
    }
}
