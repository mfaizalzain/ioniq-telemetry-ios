import Foundation
import CoreDomain

// MARK: - RouteGeo

/// Nearest-vertex geometry helpers shared by the live monitors and the re-planner.
public enum RouteGeo {
    /// Haversine distance in kilometres.
    public static func haversineKm(
        lat1: Double, lon1: Double, lat2: Double, lon2: Double
    ) -> Double {
        let r = 6371.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let a = min(
            sin(dLat / 2) * sin(dLat / 2)
                + cos(lat1 * .pi / 180.0) * cos(lat2 * .pi / 180.0)
                * sin(dLon / 2) * sin(dLon / 2),
            1.0
        )
        return r * 2 * atan2(sqrt(a), sqrt(1 - a))
    }

    /// Total length of the polyline in kilometres: haversine sum of consecutive
    /// segments. Zero for fewer than two points. This is the geometric length of the
    /// (simplified) route, which sits slightly below the provider's road distance —
    /// but it is the only length a caller has when the provider figure isn't, and it
    /// keeps projections on a scale comparable to the route's own geometry.
    public static func polylineLengthKm(points: [LatLon]) -> Double {
        guard points.count >= 2 else { return 0 }
        var total = 0.0
        for i in 1..<points.count {
            total += haversineKm(
                lat1: points[i - 1].lat, lon1: points[i - 1].lon,
                lat2: points[i].lat, lon2: points[i].lon
            )
        }
        return total
    }

    /// Index of the polyline vertex closest to `position`.
    public static func nearestIndex(position: LatLon, points: [LatLon]) -> Int {
        var bestIdx = 0
        var bestDist = Double.greatestFiniteMagnitude
        for (i, p) in points.enumerated() {
            let d = haversineKm(
                lat1: position.lat, lon1: position.lon, lat2: p.lat, lon2: p.lon
            )
            if d < bestDist { bestDist = d; bestIdx = i }
        }
        return bestIdx
    }

    /// Projects a point onto `points`, returning (distance-along-km, off-route-detour-km).
    ///
    /// Uses cumulative haversine arc length and point-to-segment projection so unevenly
    /// spaced or simplified polylines still yield accurate along-route progress and
    /// off-route distance.
    public static func projectOntoRoute(
        points: [LatLon], lat: Double, lon: Double, totalKm: Float
    ) -> (Float, Float) {
        guard !points.isEmpty else { return (0, 0) }
        if points.count == 1 {
            let d = haversineKm(lat1: points[0].lat, lon1: points[0].lon, lat2: lat, lon2: lon)
            return (0, Float(d))
        }

        var cumKm = 0.0
        var bestDist = Double.greatestFiniteMagnitude
        var bestAlongArc = 0.0

        for i in 0..<(points.count - 1) {
            let a = points[i]
            let b = points[i + 1]
            let segLen = haversineKm(lat1: a.lat, lon1: a.lon, lat2: b.lat, lon2: b.lon)

            let t: Double
            if segLen > 0 {
                let midLatRad = ((a.lat + b.lat) * 0.5) * .pi / 180.0
                let cosLat = cos(midLatRad)
                let dx = (b.lon - a.lon) * cosLat
                let dy = b.lat - a.lat
                let px = (lon - a.lon) * cosLat
                let py = lat - a.lat
                let lenSq = dx * dx + dy * dy
                t = lenSq > 0 ? min(max((px * dx + py * dy) / lenSq, 0.0), 1.0) : 0.0
            } else {
                t = 0.0
            }

            let projLat = a.lat + t * (b.lat - a.lat)
            let projLon = a.lon + t * (b.lon - a.lon)
            let dist = haversineKm(lat1: projLat, lon1: projLon, lat2: lat, lon2: lon)
            if dist < bestDist {
                bestDist = dist
                bestAlongArc = cumKm + t * segLen
            }
            cumKm += segLen
        }

        let alongKm: Float = cumKm > 0 ? Float(bestAlongArc / cumKm) * totalKm : 0
        return (alongKm, Float(bestDist))
    }
}

// MARK: - Rerouted

/// A re-plan from the current position, plus the polyline it covers.
public struct Rerouted: Sendable {
    public let plan: TripPlan
    public let remainingRoute: [LatLon]

    public init(plan: TripPlan, remainingRoute: [LatLon]) {
        self.plan = plan
        self.remainingRoute = remainingRoute
    }
}

// MARK: - RouteReplanner

/// Re-plans an in-progress trip from the driver's current position and *current*
/// state of charge, over the remaining portion of the already-routed polyline
/// (no new routing call). The alternative it returns is guaranteed reachable on
/// the current charge: `TripSolver` only expands edges whose arrival SOC stays
/// above the reserve, so a charger out of range is never chosen — and if nothing
/// (charger or destination) is reachable, `reroute` returns nil.
public final class RouteReplanner: Sendable {
    private let solver: TripSolver

    public init(solver: TripSolver = TripSolver()) {
        self.solver = solver
    }

    public func reroute(
        currentPosition: LatLon,
        liveSocPercent: Float,
        plan: TripPlan,
        routePoints: [LatLon],
        candidateChargers: [Charger],
        occupiedChargerId: String,
        paramsTemplate: SolverParams
    ) -> Rerouted? {
        if routePoints.count < 2 { return nil }

        let nearestIdx = RouteGeo.nearestIndex(position: currentPosition, points: routePoints)
        let remaining = Array(routePoints[nearestIdx...])
        if remaining.count < 2 { return nil }

        // The plan's headline distance includes each stop's round-trip detour, but what
        // lies ahead of the car is the polyline suffix itself — measure it directly.
        let remainingKm = Float(RouteGeo.polylineLengthKm(points: remaining))

        let routeChargers: [RouteCharger] = candidateChargers
            .filter { $0.id != occupiedChargerId }
            .map { c in
                let (along, detour) = RouteGeo.projectOntoRoute(
                    points: remaining, lat: c.lat, lon: c.lon, totalKm: remainingKm
                )
                return RouteCharger(charger: c, distanceAlongRouteKm: along, detourKm: detour)
            }

        // SolverParams is a struct with all lets; create a new instance with
        // overridden startSocPercent.
        let params = SolverParams(
            usableKwh: paramsTemplate.usableKwh,
            startSocPercent: liveSocPercent,
            reserveSocPercent: paramsTemplate.reserveSocPercent,
            arrivalReservePercent: paramsTemplate.arrivalReservePercent,
            chargeTargetMaxPercent: paramsTemplate.chargeTargetMaxPercent,
            avgSpeedKph: paramsTemplate.avgSpeedKph,
            consumptionKwhPer100Km: paramsTemplate.consumptionKwhPer100Km,
            packTempC: paramsTemplate.packTempC,
            priceWeight: paramsTemplate.priceWeight,
            ambientC: paramsTemplate.ambientC
        )

        guard let newPlan = solver.solve(
            origin: currentPosition,
            destination: plan.destination,
            totalRouteKm: remainingKm,
            chargers: routeChargers,
            params: params,
            // Deliberately flat: the original plan's ascent covers the whole route,
            // and most of the climbing may already be behind the car.
            elevation: nil
        ) else { return nil }

        return Rerouted(plan: newPlan, remainingRoute: remaining)
    }
}
