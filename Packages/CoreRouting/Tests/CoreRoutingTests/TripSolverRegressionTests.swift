import CoreDomain
import Foundation
import Testing
@testable import CoreRouting

/// Regressions for the charge-stop Dijkstra: the goal-break and the round-trip
/// detour both changed *which* plan the solver returns, so they need plans, not
/// just unit values.
@Suite("TripSolver")
struct TripSolverRegressionTests {

    private let origin = LatLon(lat: 52.5, lon: 13.4)
    private let destination = LatLon(lat: 48.1, lon: 11.6)

    private func charger(
        _ id: String, alongKm: Float, powerKw: Float = 150, detourKm: Float = 1
    ) -> RouteCharger {
        RouteCharger(
            charger: Charger(
                id: id, name: id, lat: 50.0, lon: 12.0,
                connectors: [Connector(type: .ccs2, powerKw: powerKw, count: 2)],
                maxPowerKw: powerKw, isOperational: true
            ),
            distanceAlongRouteKm: alongKm,
            detourKm: detourKm
        )
    }

    private var params: SolverParams {
        SolverParams(usableKwh: 74.0, startSocPercent: 90)
    }

    @Test("a later cheaper-to-finish stop beats the first node that can reach the destination")
    func goalBreak() throws {
        // From 90% on a 350 km run the 50 kW charger at 150 km is the first node
        // that can reach the destination (settles first: lowest cost-to-node), but
        // finishing through it costs a long charge. The 350 kW charger at 250 km
        // needs only a short top-up, so its total is lower — the solver must keep
        // searching past the first node that can finish instead of breaking on it.
        let slow = charger("slow", alongKm: 150, powerKw: 50)
        let fast = charger("fast", alongKm: 250, powerKw: 350)
        let plan = try #require(
            TripSolver().solve(
                origin: origin, destination: destination, totalRouteKm: 350,
                chargers: [slow, fast], params: params
            )
        )
        #expect(plan.stops.allSatisfy { $0.charger.id != "slow" })
        #expect(plan.arrivalSoc >= params.arrivalReservePercent)
    }

    @Test("a detour near the range edge is counted as a round trip")
    func roundTripDetour() throws {
        // Position a charger so that counting the detour once leaves the arrival
        // just above reserve, but counting it twice (leave the route, then rejoin
        // it) drops it below — the solver must treat it as unreachable. The same
        // charger with a small detour stays reachable as a control. The geometry
        // is derived from the same physics model the solver uses, so the test
        // stays discriminating across constant changes.
        let usableKwh = 74.0
        let model = ConsumptionModel()
        let kwhPer100 = model.segmentEnergyKwh(
            distanceKm: 100.0, speedKph: params.avgSpeedKph,
            elevationGainM: 0, ambientC: params.ambientC
        )
        let socPerKm = kwhPer100 / 100.0 / usableKwh * 100.0
        let reachKm = 80.0 / socPerKm      // distance that burns 80% SOC from 90%
        let alongKm = Float(reachKm) - 15  // ~3% above reserve with detour = 10
        let totalKm = alongKm + 150        // remaining drive is a comfortable finish

        let nearEdge = charger("edge", alongKm: alongKm, powerKw: 350, detourKm: 10)
        #expect(
            TripSolver().solve(
                origin: origin, destination: destination, totalRouteKm: totalKm,
                chargers: [nearEdge], params: params
            ) == nil
        )

        let smallDetour = charger("control", alongKm: alongKm, powerKw: 350, detourKm: 1)
        #expect(
            TripSolver().solve(
                origin: origin, destination: destination, totalRouteKm: totalKm,
                chargers: [smallDetour], params: params
            ) != nil
        )
    }

    @Test("charging cost totals price times energy across stops")
    func chargingCost() throws {
        func priced(_ id: String, _ alongKm: Float) -> RouteCharger {
            // RouteCharger.charger is a let — rebuild the charger with the price.
            return RouteCharger(
                charger: Charger(
                    id: id, name: id, lat: 50.0, lon: 12.0,
                    connectors: [Connector(type: .ccs2, powerKw: 350, count: 2)],
                    maxPowerKw: 350, isOperational: true, pricePerKwh: 0.5
                ),
                distanceAlongRouteKm: alongKm,
                detourKm: 1
            )
        }
        let plan = try #require(
            TripSolver().solve(
                origin: origin, destination: destination, totalRouteKm: 700,
                chargers: [priced("a", 150), priced("b", 300), priced("c", 450)],
                params: params
            )
        )
        let expected = plan.stops.reduce(Float(0)) { $0 + $1.energyAddedKwh * 0.5 }
        #expect(plan.totalChargingCost == expected)
    }

    @Test("charging cost is nil when any stop lacks a price")
    func chargingCostNilWithoutPrice() throws {
        func unpriced(_ id: String, _ alongKm: Float) -> RouteCharger {
            return RouteCharger(
                charger: Charger(
                    id: id, name: id, lat: 50.0, lon: 12.0,
                    connectors: [Connector(type: .ccs2, powerKw: 350, count: 2)],
                    maxPowerKw: 350, isOperational: true
                ),
                distanceAlongRouteKm: alongKm,
                detourKm: 1
            )
        }
        let plan = try #require(
            TripSolver().solve(
                origin: origin, destination: destination, totalRouteKm: 500,
                chargers: [unpriced("a", 200), unpriced("b", 400)],
                params: params
            )
        )
        #expect(plan.totalChargingCost == nil)
    }

    @Test("invalid solver parameters return nil instead of NaN/crash")
    func invalidParamsReturnNil() {
        let stop = charger("a", alongKm: 100)
        #expect(TripSolver().solve(
            origin: origin, destination: destination, totalRouteKm: 200,
            chargers: [stop], params: SolverParams(usableKwh: 0, startSocPercent: 80)
        ) == nil)
        #expect(TripSolver().solve(
            origin: origin, destination: destination, totalRouteKm: 200,
            chargers: [stop], params: SolverParams(usableKwh: 74, startSocPercent: 80, avgSpeedKph: 0)
        ) == nil)
        #expect(TripSolver().solve(
            origin: origin, destination: destination, totalRouteKm: -10,
            chargers: [stop], params: params
        ) == nil)
    }

    @Test("never exceeds chargeTargetMaxPercent and ignores chargers outside (0, totalRouteKm)")
    func respectsChargeTargetMaxAndBounds() throws {
        let p = SolverParams(usableKwh: 74.0, startSocPercent: 80, chargeTargetMaxPercent: 75)
        let behind = charger("behind", alongKm: 0)
        let valid = charger("valid", alongKm: 180, powerKw: 350, detourKm: 5)
        let beyond = charger("beyond", alongKm: 360)

        let plan = try #require(
            TripSolver().solve(
                origin: origin, destination: destination, totalRouteKm: 340,
                chargers: [behind, valid, beyond], params: p
            )
        )
        #expect(plan.stops.count == 1)
        #expect(plan.stops[0].charger.id == "valid")
        #expect(plan.stops[0].departureSoc <= p.chargeTargetMaxPercent)
        // Headline drive time includes the round-trip detour.
        let baseDriveMin = plan.legs.map(\.driveMinutes).reduce(0, +)
        #expect(plan.totalDriveMinutes > baseDriveMin)
        #expect(abs(plan.arrivalSoc - (plan.legs.last?.endSoc ?? -999)) < 0.01)
    }

    @Test("does not drop a required sub-5-minute fast-charge stop if removing it makes destination unreachable")
    func keepsRequiredFastChargeStop() throws {
        // Compute a route where the car starts at 65%, reaches a 350 kW charger at
        // ~150 km with ~48% SoC, needs only a 3-minute boost to 60% to finish with >= 20%.
        let usableKwh = 74.0
        let p = SolverParams(usableKwh: usableKwh, startSocPercent: 65, reserveSocPercent: 10, arrivalReservePercent: 20)
        let model = ConsumptionModel()
        let kwhPer100 = model.segmentEnergyKwh(
            distanceKm: 100.0, speedKph: p.avgSpeedKph, elevationGainM: 0, ambientC: p.ambientC
        )
        let socPerKm = kwhPer100 / 100.0 / usableKwh * 100.0
        // Direct arrival needs 45% SoC; make route burn 52% so direct fails by 7%,
        // while charging 48% -> 60% at 350 kW takes < 5 minutes (~2-3 min).
        let totalKm = Float(52.0 / socPerKm)
        let alongKm = Float(17.0 / socPerKm)
        let fast = charger("fast", alongKm: alongKm, powerKw: 350, detourKm: 0)

        let plan = try #require(
            TripSolver().solve(
                origin: origin, destination: destination, totalRouteKm: totalKm,
                chargers: [fast], params: p
            )
        )
        #expect(!plan.stops.isEmpty, "Required fast-charge stop must not be dropped")
        #expect(plan.arrivalSoc >= p.arrivalReservePercent)
    }
}
