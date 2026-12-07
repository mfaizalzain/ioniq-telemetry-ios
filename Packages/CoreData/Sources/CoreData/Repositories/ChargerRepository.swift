import Combine
import os
import CoreDomain
import Foundation
import MapKit
import SwiftData
private let log = Logger(subsystem: "com.fmz.ioniqtelemetry.data", category: "chargers")


/// Repository for charger data — Open Charge Map or Google Places fetch, plus a
/// local cache with a 7-day TTL shared by both.
public final class ChargerRepository: @unchecked Sendable {
    private let modelContext: ModelContext
    /// Read per request, not captured at init: the user can paste a key into
    /// Settings at any time and the next lookup must pick it up.
    private let apiKey: @Sendable () -> String
    /// Which source to fetch from, and the Google key behind the Places option.
    /// Both are closures for the same reason as `apiKey`.
    private let source: @Sendable () -> ChargerSource
    private let googleApiKey: @Sendable () -> String
    private let session: URLSession

    private let _servingCachedData = CurrentValueSubject<Bool, Never>(false)
    public var servingCachedData: AnyPublisher<Bool, Never> {
        _servingCachedData.eraseToAnyPublisher()
    }

    /// Set by `noteSourceChanged()`; the next `loadArea` re-fetches from the new
    /// source instead of trusting rows written by the previous one.
    private let _sourceChanged = CurrentValueSubject<Bool, Never>(false)

    private static let cacheTTL: TimeInterval = 7 * 24 * 60 * 60

    private static let connectorMap: [Int: ConnectorType] = [
        33: .ccs2,
        32: .ccs1,
        2: .chademo,
        25: .type2,
        1036: .type2,
        27: .teslaSupercharger,
        30: .nacs
    ]

    /// Google's EV connector vocabulary. `EV_CONNECTOR_TYPE_TESLA` is the pre-NACS
    /// spelling and still appears, so both land on the same pair of cases.
    private static let googleConnectorMap: [String: ConnectorType] = [
        "EV_CONNECTOR_TYPE_CCS_COMBO_1": .ccs1,
        "EV_CONNECTOR_TYPE_CCS_COMBO_2": .ccs2,
        "EV_CONNECTOR_TYPE_CHADEMO": .chademo,
        "EV_CONNECTOR_TYPE_TYPE_2": .type2,
        "EV_CONNECTOR_TYPE_NACS": .nacs,
        "EV_CONNECTOR_TYPE_TESLA": .teslaSupercharger
    ]

    /// Keep the public nearby search aligned with Android: Google Places returns at
    /// most 20 results per circle, so the search circle must match the requested
    /// area before the final distance filter is applied.
    public static let nearbyRadiusKm: Double = 10.0
    /// The in-car surface uses the same wider pool as Android Auto.
    public static let inCarRadiusKm: Double = 25.0
    private static let googleDefaultTileRadiusKm: Double = 10.0
    private static let googleMaxTileRadiusKm: Double = 50.0
    private static let googleMaxTiles = 16
    private static let googleMaxResults = 20

    public init(
        modelContext: ModelContext,
        apiKey: @escaping @Sendable () -> String,
        source: @escaping @Sendable () -> ChargerSource = { .openChargeMap },
        googleApiKey: @escaping @Sendable () -> String = { "" },
        session: URLSession = NetworkSession.shared
    ) {
        self.modelContext = modelContext
        self.apiKey = apiKey
        self.source = source
        self.googleApiKey = googleApiKey
        self.session = session
    }

    // MARK: - Public API

    /// The canonical phone-sized nearby search, matching Android's 10 km lookup.
    public func chargersNearby(center: LatLon, forceRefresh: Bool = false) async throws -> [Charger] {
        try await chargersNear(
            center: center,
            radiusKm: Self.nearbyRadiusKm,
            forceRefresh: forceRefresh
        )
    }

    /// The canonical in-car nearby search, matching Android Auto's 25 km pool.
    public func chargersForInCar(center: LatLon) async throws -> [Charger] {
        try await chargersNear(center: center, radiusKm: Self.inCarRadiusKm)
    }

    public func chargersNear(center: LatLon) async throws -> [Charger] {
        try await chargersNear(center: center, radiusKm: Self.nearbyRadiusKm)
    }

    /// Generic radius search for route/destination-specific consumers.
    public func chargersNear(
        center: LatLon,
        radiusKm: Double,
        forceRefresh: Bool = false
    ) async throws -> [Charger] {
        let dLat = radiusKm / 111.0
        let dLon = radiusKm / (111.0 * max(cos(center.lat * .pi / 180.0), 0.2))
        let chargers = try await loadArea(
            minLat: center.lat - dLat, minLon: center.lon - dLon,
            maxLat: center.lat + dLat, maxLon: center.lon + dLon,
            // Google Places tiles this exact box using the same policy as Android.
            appleCenters: [center],
            forceRefresh: forceRefresh
        )
        return chargers
            .filter { !$0.isRestricted && approxDistanceKm(center, LatLon(lat: $0.lat, lon: $0.lon)) <= radiusKm }
            .sorted { approxDistanceKm(center, LatLon(lat: $0.lat, lon: $0.lon)) < approxDistanceKm(center, LatLon(lat: $1.lat, lon: $1.lon)) }
    }

    public func chargersAlongRoute(routePoints: [LatLon], corridorKm: Double = 5.0) async throws -> [Charger] {
        guard !routePoints.isEmpty else { return [] }
        let rawMinLat = routePoints.map(\.lat).min()!
        let rawMaxLat = routePoints.map(\.lat).max()!
        let midLat = (rawMinLat + rawMaxLat) / 2.0
        let kmPerLon = 111.0 * max(cos(midLat * .pi / 180.0), 0.2)
        let minLat = rawMinLat - corridorKm / 111.0
        let maxLat = rawMaxLat + corridorKm / 111.0
        let minLon = routePoints.map(\.lon).min()! - corridorKm / kmPerLon
        let maxLon = routePoints.map(\.lon).max()! + corridorKm / kmPerLon

        let chargers = try await loadArea(
            minLat: minLat, minLon: minLon, maxLat: maxLat, maxLon: maxLon,
            // Follow the road rather than tiling the whole bounding box: a route's
            // box is mostly empty countryside, and every tile is a billed request.
            appleCenters: sampleAlongRoute(routePoints)
        )
        return chargers.filter { charger in
            !charger.isRestricted && routePoints.contains { p in
                approxDistanceKm(p, LatLon(lat: charger.lat, lon: charger.lon)) <= corridorKm
            }
        }
    }

    public func clearCache() throws {
        let descriptor = FetchDescriptor<ChargerEntity>()
        let all = try modelContext.fetch(descriptor)
        for entity in all { modelContext.delete(entity) }
        try modelContext.save()
    }

    /// Marks all cached rows as suspect because the charger source changed. The
    /// next area load re-fetches from the new provider and never mixes providers.
    public func noteSourceChanged() {
        _sourceChanged.value = true
    }

    // MARK: - Private

    private struct ChargerRowData: Sendable {
        let id: String
        let name: String
        let address: String?
        let lat: Double
        let lon: Double
        let geohash: String
        let maxPowerKw: Float
        let connectorsJson: String
        let `operator`: String?
        let isOperational: Bool
        let pricePerKwh: Float?
        let cachedAt: Date
        let isRestricted: Bool
        let usageTypeId: Int?
        let usageCost: String?

        func makeEntity() -> ChargerEntity {
            ChargerEntity(
                id: id,
                name: name,
                address: address,
                lat: lat,
                lon: lon,
                geohash: geohash,
                maxPowerKw: maxPowerKw,
                connectorsJson: connectorsJson,
                operator: `operator`,
                isOperational: isOperational,
                pricePerKwh: pricePerKwh,
                cachedAt: cachedAt,
                isRestricted: isRestricted,
                usageTypeId: usageTypeId,
                usageCost: usageCost
            )
        }
    }

    private struct CachedBoxSnapshot: Sendable {
        let chargers: [Charger]
        let oldestCachedAt: Date?
    }

    private func loadArea(
        minLat: Double,
        minLon: Double,
        maxLat: Double,
        maxLon: Double,
        appleCenters: [LatLon],
        forceRefresh: Bool = false
    ) async throws -> [Charger] {
        let prefixes = Geohash.coveringPrefixes(minLat: minLat, minLon: minLon, maxLat: maxLat, maxLon: maxLon, precision: 4)
        let now = Date()
        let currentSource = source()
        let wantedPrefixes = Self.sourcePrefixes(currentSource)
        // A source switch forces the next fetch even when rows look fresh.
        // Only clear the flag once a refresh actually succeeds.
        let sourceChanged = _sourceChanged.value

        let initial = try await cachedSnapshotInBox(
            prefixes: prefixes,
            minLat: minLat,
            minLon: minLon,
            maxLat: maxLat,
            maxLon: maxLon,
            wantedPrefixes: wantedPrefixes
        )
        // Match Android: one old row means the covered area is stale. Using the
        // newest row can leave a partially stale Plan result on screen.
        let oldest = initial.oldestCachedAt
        let stale = forceRefresh ||
            sourceChanged ||
            oldest == nil ||
            now.timeIntervalSince(oldest!) > Self.cacheTTL

        var refreshError: (any Error)?
        if stale {
            do {
                switch currentSource {
                case .openChargeMap:
                    try await refreshArea(minLat: minLat, minLon: minLon, maxLat: maxLat, maxLon: maxLon)
                case .googlePlaces:
                    try await refreshGooglePlaces(
                        minLat: minLat, minLon: minLon, maxLat: maxLat, maxLon: maxLon
                    )
                case .appleMaps:
                    do {
                        try await refreshAppleMaps(centers: appleCenters)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        _servingCachedData.value = true
                        throw error
                    }
                case .combined:
                    // OCM and Apple Maps are independent providers: if OCM
                    // fails, Apple Maps can still fill the box so the user
                    // isn't left with nothing.
                    var ocmError: (any Error)?
                    var appleError: (any Error)?
                    do {
                        try await refreshArea(minLat: minLat, minLon: minLon, maxLat: maxLat, maxLon: maxLon)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        ocmError = error
                    }

                    do {
                        try await refreshAppleMaps(centers: appleCenters)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        appleError = error
                    }

                    if ocmError == nil || appleError == nil {
                        try await deduplicateCombined(
                            minLat: minLat, minLon: minLon, maxLat: maxLat, maxLon: maxLon
                        )
                        _servingCachedData.value = false
                    } else {
                        _servingCachedData.value = true
                        throw ocmError ?? appleError!
                    }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Same-source cached data can still be useful during an outage,
                // but rows from another provider must never be shown as results
                // from the selected source.
                refreshError = error
            }
        }

        if let refreshError {
            // Refresh failed: serve only rows belonging to the selected source.
            // This matches Android: same-source cached rows remain usable, while
            // a source switch with no rows stays empty instead of displaying
            // unrelated old-provider results.
            let after = try await cachedSnapshotInBox(
                prefixes: prefixes,
                minLat: minLat,
                minLon: minLon,
                maxLat: maxLat,
                maxLon: maxLon,
                wantedPrefixes: wantedPrefixes
            )
            if after.chargers.isEmpty { throw refreshError }
            return after.chargers
        }

        // Clean refresh (or fresh cache): clear pending source-change flag,
        // mark data as fresh, and return only the current source's rows.
        if sourceChanged {
            _sourceChanged.value = false
        }
        _servingCachedData.value = false
        let fresh = try await cachedSnapshotInBox(
            prefixes: prefixes,
            minLat: minLat,
            minLon: minLon,
            maxLat: maxLat,
            maxLon: maxLon,
            wantedPrefixes: wantedPrefixes
        )
        return fresh.chargers
    }

    private func cachedSnapshotInBox(
        prefixes: Set<String>,
        minLat: Double,
        minLon: Double,
        maxLat: Double,
        maxLon: Double,
        wantedPrefixes: [String]
    ) async throws -> CachedBoxSnapshot {
        try await MainActor.run {
            let rows = try cachedInBox(
                prefixes: prefixes,
                minLat: minLat,
                minLon: minLon,
                maxLat: maxLat,
                maxLon: maxLon
            )
            let filtered = rows.filter { entity in
                wantedPrefixes.contains { entity.id.hasPrefix($0) }
            }
            let oldest = filtered.map(\.cachedAt).min()
            return CachedBoxSnapshot(
                chargers: filtered.map(entityToDomain),
                oldestCachedAt: oldest
            )
        }
    }

    /// All cached rows inside the box, deduplicated by id.
    private func cachedInBox(
        prefixes: Set<String>,
        minLat: Double,
        minLon: Double,
        maxLat: Double,
        maxLon: Double
    ) throws -> [ChargerEntity] {
        var seen = Set<String>()
        var rows: [ChargerEntity] = []
        for prefix in prefixes {
            for entity in try byGeohashPrefix(prefix) {
                guard !seen.contains(entity.id) else { continue }
                guard entity.lat >= minLat && entity.lat <= maxLat && entity.lon >= minLon && entity.lon <= maxLon else { continue }
                seen.insert(entity.id)
                rows.append(entity)
            }
        }
        return rows
    }

    /// The id prefixes a source writes to the cache, used to show only the
    /// current source's rows once its refresh has succeeded.
    private static func sourcePrefixes(_ source: ChargerSource) -> [String] {
        switch source {
        case .openChargeMap: return ["ocm-"]
        case .googlePlaces: return ["gp-"]
        case .appleMaps: return ["apple-"]
        case .combined: return ["ocm-", "apple-"]
        }
    }

    private func byGeohashPrefix(_ prefix: String) throws -> [ChargerEntity] {
        let descriptor = FetchDescriptor<ChargerEntity>(
            predicate: #Predicate { $0.geohash.starts(with: prefix) }
        )
        return try modelContext.fetch(descriptor)
    }

    private func refreshArea(minLat: Double, minLon: Double, maxLat: Double, maxLon: Double) async throws {
        let key = apiKey().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            _servingCachedData.value = true
            throw ChargerError.missingApiKey
        }

        var components = URLComponents(string: "https://api.openchargemap.io/v3/poi/")!
        components.queryItems = [
            .init(name: "output", value: "json"),
            .init(name: "maxresults", value: "500"),
            .init(name: "boundingbox", value: "(\(minLat),\(minLon)),(\(maxLat),\(maxLon))")
        ]
        guard let url = components.url else { throw ChargerError.badRequest }
        var request = URLRequest(url: url)
        request.setValue(key, forHTTPHeaderField: "X-API-Key")

        do {
            let (data, response) = try await session.dataWithRetry(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                _servingCachedData.value = true
                throw ChargerError.httpStatus(http.statusCode)
            }
            let pois = try JSONDecoder().decode([OCMPoi].self, from: data)
            let now = Date()
            let rows = pois.compactMap { poiToRowData($0, now: now) }

            try await MainActor.run {
                try replaceCachedRows(
                    in: minLat...maxLat,
                    lon: minLon...maxLon,
                    sourcePrefix: "ocm-",
                    with: rows.map { $0.makeEntity() }
                )
                try modelContext.save()
            }
            _servingCachedData.value = false
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ChargerError {
            throw error
        } catch {
            _servingCachedData.value = true
            throw ChargerError.transport(error)
        }
    }

    /// A successful provider response is authoritative for its source and area.
    /// Remove rows that disappeared before inserting the new snapshot; otherwise
    /// a charger removed from OCM remains visible until the cache TTL expires.
    private func replaceCachedRows(
        in latitude: ClosedRange<Double>,
        lon longitude: ClosedRange<Double>,
        sourcePrefix: String,
        with entities: [ChargerEntity]
    ) throws {
        let minLat = latitude.lowerBound
        let maxLat = latitude.upperBound
        let minLon = longitude.lowerBound
        let maxLon = longitude.upperBound
        let descriptor = FetchDescriptor<ChargerEntity>(
            predicate: #Predicate {
                $0.lat >= minLat && $0.lat <= maxLat &&
                $0.lon >= minLon && $0.lon <= maxLon &&
                $0.id.starts(with: sourcePrefix)
            }
        )
        let cached = try modelContext.fetch(descriptor)
        for entity in cached {
            modelContext.delete(entity)
        }
        for entity in entities { modelContext.insert(entity) }
    }

    // MARK: - Google Places

    /// Thins a route down to the Apple Maps search centres worth querying.
    ///
    /// Tiles overlap slightly at this spacing so a charger sitting between two
    /// samples is still inside one of them. Long routes are decimated to the
    /// provider request ceiling rather than refused.
    private func sampleAlongRoute(_ points: [LatLon]) -> [LatLon] {
        guard let first = points.first else { return [] }
        let spacingKm = Self.googleDefaultTileRadiusKm * 1.6

        var centers: [LatLon] = [first]
        for point in points.dropFirst() {
            guard let last = centers.last else { break }
            if approxDistanceKm(last, point) >= spacingKm { centers.append(point) }
        }
        if let last = points.last, centers.last.map({ approxDistanceKm($0, last) > spacingKm / 2 }) == true {
            centers.append(last)
        }

        guard centers.count > Self.googleMaxTiles else { return centers }
        // Keep the ends and spread the rest evenly, so the thinning shows up as
        // coarser coverage over the whole route rather than a truncated one.
        let stride = Double(centers.count - 1) / Double(Self.googleMaxTiles - 1)
        return (0..<Self.googleMaxTiles).map { centers[Int((Double($0) * stride).rounded())] }
    }

    private struct GoogleTile {
        let center: LatLon
        let radiusM: Double
    }

    /// Same tiling policy as Android's PlacesChargerSource. A 10 km nearby box
    /// produces one 10 km circle; larger areas grow the circle until no more than
    /// 16 billed requests are needed, capped by Places' 50 km limit.
    private func googleTiles(
        minLat: Double,
        minLon: Double,
        maxLat: Double,
        maxLon: Double
    ) -> [GoogleTile] {
        let midLat = (minLat + maxLat) / 2
        let kmPerLon = 111.0 * max(cos(midLat * .pi / 180), 0.2)
        let heightKm = max((maxLat - minLat) * 111.0, 0.001)
        let widthKm = max((maxLon - minLon) * kmPerLon, 0.001)

        var radiusKm = Self.googleDefaultTileRadiusKm
        while radiusKm < Self.googleMaxTileRadiusKm &&
                googleTileCount(widthKm: widthKm, heightKm: heightKm, radiusKm: radiusKm) > Self.googleMaxTiles {
            radiusKm = min(radiusKm * 1.5, Self.googleMaxTileRadiusKm)
        }

        let stepKm = radiusKm * sqrt(2.0)
        let columns = max(Int(ceil(widthKm / stepKm)), 1)
        let rows = max(Int(ceil(heightKm / stepKm)), 1)
        let latStep = (maxLat - minLat) / Double(rows)
        let lonStep = (maxLon - minLon) / Double(columns)

        return (0..<rows).flatMap { row in
            (0..<columns).map { column in
                GoogleTile(
                    center: LatLon(
                        lat: minLat + latStep * (Double(row) + 0.5),
                        lon: minLon + lonStep * (Double(column) + 0.5)
                    ),
                    radiusM: radiusKm * 1000.0
                )
            }
        }.prefix(Self.googleMaxTiles).map { $0 }
    }

    private func googleTileCount(widthKm: Double, heightKm: Double, radiusKm: Double) -> Int {
        let stepKm = radiusKm * sqrt(2.0)
        return max(Int(ceil(widthKm / stepKm)), 1) * max(Int(ceil(heightKm / stepKm)), 1)
    }

    private func refreshGooglePlaces(
        minLat: Double,
        minLon: Double,
        maxLat: Double,
        maxLon: Double
    ) async throws {
        let key = googleApiKey().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else {
            _servingCachedData.value = true
            throw ChargerError.missingGoogleKey
        }
        let now = Date()
        var inserted = 0
        var fetchedRows: [ChargerRowData] = []
        var lastError: (any Error)?

        for tile in googleTiles(minLat: minLat, minLon: minLon, maxLat: maxLat, maxLon: maxLon) {
            try Task.checkCancellation()
            do {
                let rows = try await fetchGoogleCircle(
                    center: tile.center, radiusM: tile.radiusM, key: key, now: now
                )
                inserted += rows.count
                fetchedRows.append(contentsOf: rows)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as ChargerError {
                lastError = error
                if case .googleHttpStatus(let code) = error,
                   code == 401 || code == 403 || code == 429 {
                    break
                }
            } catch {
                // One tile failing shouldn't discard the tiles that worked.
                lastError = error
            }
        }

        var seenIds = Set<String>()
        let uniqueFetchedRows = fetchedRows.filter { seenIds.insert($0.id).inserted }

        if inserted == 0, let lastError {
            _servingCachedData.value = true
            throw lastError
        }
        let hadPartialFailure = lastError != nil
        try await MainActor.run {
            let entities = uniqueFetchedRows.map { $0.makeEntity() }
            if !hadPartialFailure {
                try replaceCachedRows(
                    in: minLat...maxLat,
                    lon: minLon...maxLon,
                    sourcePrefix: "gp-",
                    with: entities
                )
            } else {
                // Preserve old rows when one tile failed, but still retain successful
                // tile results for the next query.
                for entity in entities { modelContext.insert(entity) }
            }
            try modelContext.save()
        }
        _servingCachedData.value = false
    }

    private func fetchGoogleCircle(
        center: LatLon,
        radiusM: Double,
        key: String,
        now: Date
    ) async throws -> [ChargerRowData] {
        var request = URLRequest(url: URL(string: "https://places.googleapis.com/v1/places:searchNearby")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "X-Goog-Api-Key")
        // The field mask decides the billing SKU. `evChargeOptions` is what makes
        // these places usable as chargers rather than pins on a map.
        request.setValue(
            "places.id,places.displayName,places.formattedAddress,places.location,places.evChargeOptions",
            forHTTPHeaderField: "X-Goog-FieldMask"
        )
        request.httpBody = try JSONEncoder().encode(PlacesNearbyRequest(
            includedTypes: ["electric_vehicle_charging_station"],
            maxResultCount: Self.googleMaxResults,
            locationRestriction: .init(circle: .init(
                center: .init(latitude: center.lat, longitude: center.lon),
                radius: radiusM
            ))
        ))

        do {
            let (data, response) = try await session.dataWithRetry(for: request)
            // Recorded only after receiving a response so failed/offline requests aren't counted.
            PlacesUsageCounter.shared.record()
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw ChargerError.googleHttpStatus(http.statusCode)
            }
            let decoded = try JSONDecoder().decode(PlacesNearbyResponse.self, from: data)
            return decoded.places.compactMap { placeToRowData($0, now: now) }
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ChargerError {
            throw error
        } catch {
            throw ChargerError.transport(error)
        }
    }

    private func placeToRowData(_ place: PlacesNearbyResponse.Place, now: Date) -> ChargerRowData? {
        guard let id = place.id,
              let lat = place.location?.latitude,
              let lon = place.location?.longitude
        else { return nil }

        let aggregation = place.evChargeOptions?.connectorAggregation ?? []
        let connectors: [Connector] = aggregation.compactMap { entry in
            guard let type = entry.type.flatMap({ Self.googleConnectorMap[$0] }) else { return nil }
            return Connector(
                type: type,
                powerKw: Float(entry.maxChargeRateKw ?? 0),
                count: entry.count ?? 1
            )
        }
        let connectorsJson = (try? JSONEncoder().encode(connectors)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"

        return ChargerRowData(
            id: "gp-\(id)",
            name: place.displayName?.text ?? "Charger",
            address: place.formattedAddress,
            lat: lat,
            lon: lon,
            geohash: Geohash.encode(lat: lat, lon: lon, precision: 6),
            maxPowerKw: connectors.map(\.powerKw).max() ?? 0,
            connectorsJson: connectorsJson,
            // Places reports no network operator, price or access policy, so those
            // stay empty rather than being guessed at.
            operator: nil,
            // Match Android: Places nearby results are treated as usable here;
            // live occupancy is a separate, optional enrichment.
            isOperational: true,
            pricePerKwh: nil,
            cachedAt: now,
            isRestricted: false,
            usageTypeId: nil,
            usageCost: nil
        )
    }

    // MARK: - Errors

public enum ChargerError: LocalizedError {
    case missingApiKey
    case missingGoogleKey
    case badRequest
    case httpStatus(Int)
    case googleHttpStatus(Int)
    case transport(any Error)

    public var errorDescription: String? {
        switch self {
        case .missingApiKey:
            return "Add an Open Charge Map key in Settings to look up chargers."
        case .missingGoogleKey:
            return "Add a Google Maps key in Settings to look up chargers with Google Places."
        case .googleHttpStatus(let code) where code == 401 || code == 403:
            return "Google rejected the key. Check that the Places API (New) is enabled for it."
        case .googleHttpStatus(let code):
            return "Google Places returned an error (HTTP \(code))."
        case .badRequest:
            return "Could not build the charger request."
        case .httpStatus(let code) where code == 401 || code == 403:
            return "Open Charge Map rejected the key. Check it in Settings."
        case .httpStatus(let code):
            return "Charger database returned an error (HTTP \(code))."
        case .transport(let error):
            // The underlying URLError becomes advice ("you appear to be offline")
            // rather than Foundation's hostname-resolution wording.
            return error.userMessage(subject: "Charger search")
        }
    }
}

// MARK: - Mapping

    private func poiToRowData(_ poi: OCMPoi, now: Date) -> ChargerRowData? {
        guard let id = poi.ID,
              let lat = poi.AddressInfo?.Latitude,
              let lon = poi.AddressInfo?.Longitude
        else { return nil }

        let connections = poi.Connections ?? []
        let connectors: [Connector] = connections.compactMap { c in
            guard let type = Self.connectorMap[c.ConnectionTypeID ?? -1] else { return nil }
            return Connector(type: type, powerKw: Float(c.PowerKW ?? 0), count: c.Quantity ?? 1)
        }

        let connectorsJson = (try? JSONEncoder().encode(connectors)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let maxPower = connections.compactMap(\.PowerKW).max() ?? 0
        let isRestricted = ChargerAccess.isRestricted(
            usageTypeId: poi.UsageType?.ID,
            isAccessKeyRequired: poi.UsageType?.IsAccessKeyRequired,
            name: poi.AddressInfo?.Title
        )

        // Build address from OCM AddressInfo fields
        let addressLine1 = poi.AddressInfo?.AddressLine1
        let town = poi.AddressInfo?.Town
        let address: String? = {
            switch (addressLine1, town) {
            case let (a?, t?): return "\(a), \(t)"
            case let (a?, nil): return a
            case let (nil, t?): return t
            case (nil, nil): return nil
            }
        }()

        return ChargerRowData(
            id: "ocm-\(id)",
            name: poi.AddressInfo?.Title ?? "Charger",
            address: address,
            lat: lat,
            lon: lon,
            geohash: Geohash.encode(lat: lat, lon: lon, precision: 6),
            maxPowerKw: Float(maxPower),
            connectorsJson: connectorsJson,
            operator: poi.OperatorInfo?.Title,
            isOperational: poi.StatusType?.IsOperational ?? true,
            pricePerKwh: parsePricePerKwh(poi.UsageCost),
            cachedAt: now,
            isRestricted: isRestricted,
            usageTypeId: poi.UsageType?.ID,
            usageCost: poi.UsageCost
        )
    }

    private func entityToDomain(_ entity: ChargerEntity) -> Charger {
        let connectors: [Connector] = {
            if let data = entity.connectorsJson.data(using: .utf8),
               let decoded = try? JSONDecoder().decode([Connector].self, from: data) {
                return decoded
            }
            return []
        }()

        return Charger(
            id: entity.id,
            name: entity.name,
            address: entity.address,
            lat: entity.lat,
            lon: entity.lon,
            connectors: connectors,
            maxPowerKw: entity.maxPowerKw,
            operator: entity.operator,
            isOperational: entity.isOperational,
            pricePerKwh: entity.pricePerKwh,
            lastVerified: entity.cachedAt,
            // Re-evaluated on read so rows cached under an older rule are corrected
            // immediately rather than after the 7-day TTL expires.
            isRestricted: entity.isRestricted || ChargerAccess.isRestricted(
                usageTypeId: entity.usageTypeId,
                isAccessKeyRequired: nil,
                name: entity.name
            ),
            usageCost: entity.usageCost,
            hasLiveStatus: entity.hasLiveStatus
        )
    }

    // MARK: - Helpers

    /// Best-effort parse of an OCM cost string like "£0.45/kWh" or "€0,45/kWh" → 0.45.
    /// Checks for a numeric per-kWh rate before falling back to "free", so strings
    /// like "Free parking, £0.50/kWh" resolve to 0.50 rather than 0.
    func parsePricePerKwh(_ cost: String?) -> Float? {
        guard let cost, !cost.isEmpty else { return nil }

        let pattern = #"(\d+(?:[.,]\d+)?)\s*(?:(?:€|\$|£|USD|EUR|GBP|RM|MYR)\s*)?(?:(?:/|\bper\b)\s*)?kwh\b"#
        if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
            let range = NSRange(cost.startIndex..., in: cost)
            if let match = regex.firstMatch(in: cost, range: range),
               let captureRange = Range(match.range(at: 1), in: cost) {
                let normalized = cost[captureRange].replacingOccurrences(of: ",", with: ".")
                if let value = Float(normalized) {
                    return value
                }
            }
        }

        if cost.localizedCaseInsensitiveContains("free") { return 0 }
        return nil
    }

    public func approxDistanceKm(_ a: LatLon, _ b: LatLon) -> Double {
        let dLat = (a.lat - b.lat) * 111.0
        let dLon = (a.lon - b.lon) * 111.0 * cos((a.lat + b.lat) / 2 * .pi / 180.0)
        return sqrt(dLat * dLat + dLon * dLon)
    }

    // MARK: - Apple Maps

    private struct AppleMapsItemData: Sendable {
        let id: String
        let name: String
        let address: String?
        let lat: Double
        let lon: Double
    }

    /// Searches for EV chargers near each centre point via MKLocalSearch and
    /// persists results (name, address, location only — Apple's POI data has
    /// no pricing, connector type or operator information).
    private func refreshAppleMaps(centers: [LatLon]) async throws {
        let now = Date()
        var discovered: [AppleMapsItemData] = []
        var succeededCenters = 0
        var lastError: (any Error)?

        for center in centers {
            try Task.checkCancellation()
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = "EV charger"
            request.region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: center.lat, longitude: center.lon),
                latitudinalMeters: 30_000,
                longitudinalMeters: 30_000
            )
            request.resultTypes = [.pointOfInterest]
            let search = MKLocalSearch(request: request)
            do {
                let response = try await search.start()
                succeededCenters += 1
                for item in response.mapItems {
                    guard let loc = item.placemark.location else { continue }
                    let lat = loc.coordinate.latitude
                    let lon = loc.coordinate.longitude
                    let name = item.name ?? "EV Charger"
                    let address = Self.appleAddress(from: item.placemark)
                    let id = "apple-\(Geohash.encode(lat: lat, lon: lon, precision: 10))"
                    discovered.append(AppleMapsItemData(
                        id: id, name: name, address: address, lat: lat, lon: lon
                    ))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as MKError where error.code == .placemarkNotFound {
                succeededCenters += 1
            } catch {
                log.error("[ChargerRepo] Apple Maps search failed near (\(center.lat), \(center.lon)): \(error)")
                lastError = error
            }
        }

        if succeededCenters == 0, let lastError {
            throw lastError
        }

        let itemsToPersist = discovered
        let inserted: Int = try await MainActor.run {
            var count = 0
            for item in itemsToPersist {
                let id = item.id
                let existing = try modelContext.fetch(
                    FetchDescriptor<ChargerEntity>(
                        predicate: #Predicate { $0.id == id }
                    )
                )
                if let cached = existing.first {
                    cached.cachedAt = now
                    cached.name = item.name
                    if let address = item.address {
                        cached.address = address
                    }
                    continue
                }
                let entity = ChargerEntity(
                    id: id,
                    name: item.name,
                    address: item.address,
                    lat: item.lat,
                    lon: item.lon,
                    geohash: Geohash.encode(lat: item.lat, lon: item.lon, precision: 6),
                    maxPowerKw: 0,
                    connectorsJson: "[]",
                    operator: nil,
                    isOperational: true,
                    pricePerKwh: nil,
                    cachedAt: now,
                    isRestricted: false,
                    usageTypeId: nil,
                    usageCost: nil
                )
                modelContext.insert(entity)
                count += 1
            }
            try modelContext.save()
            return count
        }
        log.info("[ChargerRepo] Apple Maps: \(inserted) chargers found near \(centers.count) centre(s)")
    }

    /// Formats an address from an Apple Maps placemark. MKPlacemark splits the
    /// address into structured fields, so this joins the street and city the
    /// same way the OCM path does — no street or city means no address.
    private static func appleAddress(from placemark: MKPlacemark) -> String? {
        var parts: [String] = []
        if let number = placemark.subThoroughfare, !number.isEmpty {
            parts.append(number)
        }
        if let street = placemark.thoroughfare, !street.isEmpty {
            parts.append(street)
        }
        if let city = placemark.locality, !city.isEmpty {
            parts.append(city)
        }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Removes Apple Maps entries that are within 200m of an OCM entry in the
    /// refreshed bounding box. OCM has richer data (pricing, connectors), so
    /// Apple Maps duplicates are dropped to keep results clean.
    private func deduplicateCombined(
        minLat: Double,
        minLon: Double,
        maxLat: Double,
        maxLon: Double
    ) async throws {
        let marginLat = 0.003
        let midLat = (minLat + maxLat) / 2.0
        let marginLon = 0.003 / max(cos(midLat * .pi / 180.0), 0.2)
        let qMinLat = minLat - marginLat
        let qMaxLat = maxLat + marginLat
        let qMinLon = minLon - marginLon
        let qMaxLon = maxLon + marginLon

        let removedCount: Int = try await MainActor.run {
            let descriptor = FetchDescriptor<ChargerEntity>(
                predicate: #Predicate {
                    $0.lat >= qMinLat && $0.lat <= qMaxLat &&
                    $0.lon >= qMinLon && $0.lon <= qMaxLon
                }
            )
            let scoped = try modelContext.fetch(descriptor)
            let ocm = scoped.filter { $0.id.hasPrefix("ocm-") }
            let apple = scoped.filter { $0.id.hasPrefix("apple-") }
            var toDelete = Set<ChargerEntity>()
            for a in apple {
                for o in ocm {
                    let d = approxDistanceKm(
                        LatLon(lat: a.lat, lon: a.lon),
                        LatLon(lat: o.lat, lon: o.lon)
                    )
                    if d < 0.2 { // 200m
                        toDelete.insert(a)
                        break
                    }
                }
            }
            for entity in toDelete {
                modelContext.delete(entity)
            }
            if !toDelete.isEmpty {
                try modelContext.save()
            }
            return toDelete.count
        }
        if removedCount > 0 {
            log.info("[ChargerRepo] Dedup: removed \(removedCount) Apple Maps chargers near OCM entries")
        }
    }
}

// MARK: - Google Places API Models

private struct PlacesNearbyRequest: Encodable {
    struct LocationRestriction: Encodable {
        struct Circle: Encodable {
            struct Center: Encodable {
                let latitude: Double
                let longitude: Double
            }
            let center: Center
            let radius: Double
        }
        let circle: Circle
    }

    let includedTypes: [String]
    let maxResultCount: Int
    let locationRestriction: LocationRestriction
}

private struct PlacesNearbyResponse: Decodable {
    struct Place: Decodable {
        struct DisplayName: Decodable { let text: String? }
        struct Location: Decodable {
            let latitude: Double?
            let longitude: Double?
        }
        struct EvChargeOptions: Decodable {
            struct ConnectorAggregation: Decodable {
                let type: String?
                let maxChargeRateKw: Double?
                let count: Int?
                let availableCount: Int?
            }
            let connectorCount: Int?
            let connectorAggregation: [ConnectorAggregation]?
        }

        let id: String?
        let displayName: DisplayName?
        let formattedAddress: String?
        let location: Location?
        let evChargeOptions: EvChargeOptions?
        let businessStatus: String?
    }

    let places: [Place]

    private enum CodingKeys: String, CodingKey { case places }

    /// Places omits the array entirely when nothing matches.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        places = try container.decodeIfPresent([Place].self, forKey: .places) ?? []
    }
}

// MARK: - OCM API Models

private struct OCMPoi: Codable {
    let ID: Int?
    let AddressInfo: OCMAddressInfo?
    let Connections: [OCMConnection]?
    let OperatorInfo: OCMOperatorInfo?
    let StatusType: OCMStatusType?
    let UsageType: OCMUsageType?
    let UsageCost: String?
}

private struct OCMAddressInfo: Codable {
    let Title: String?
    let AddressLine1: String?
    let Town: String?
    let Latitude: Double?
    let Longitude: Double?
}

private struct OCMConnection: Codable {
    let ConnectionTypeID: Int?
    let PowerKW: Double?
    let Quantity: Int?
}

private struct OCMOperatorInfo: Codable {
    let Title: String?
}

private struct OCMStatusType: Codable {
    let IsOperational: Bool?
}

private struct OCMUsageType: Codable {
    let ID: Int?
    let IsAccessKeyRequired: Bool?
}
