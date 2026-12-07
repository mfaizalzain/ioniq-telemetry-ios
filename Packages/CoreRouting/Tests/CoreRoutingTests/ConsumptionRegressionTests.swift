import Foundation
import Testing
@testable import CoreRouting

struct ChargeCurveRegressionTests {

    @Test("empty curve reports zero instead of crashing")
    func emptyCurveIsSafe() {
        let curve = ChargeCurve(curve: [])
        // Old code force-unwrapped curve.first! / curve.last! and crashed on an
        // empty (public-init) curve.
        #expect(curve.powerAtSoc(socPercent: 50) == 0)
        #expect(curve.chargeMinutes(fromSocPercent: 20, toSocPercent: 80, usableKwh: 77.4) == 0)
    }

    @Test("curve interpolates and clamps to the station limit")
    func normalInterpolation() {
        let curve = ChargeCurve(stationLimitKw: 100)
        #expect(curve.powerAtSoc(socPercent: 50) <= 100)
        #expect(curve.powerAtSoc(socPercent: 0) > 0)
        #expect(curve.energyAddedKwh(fromSocPercent: 50, toSocPercent: 80, usableKwh: 77.4) > 0)
    }

    @Test("out-of-range SOC inputs are clamped to 0...100")
    func clampsSocBounds() {
        let curve = ChargeCurve(stationLimitKw: 200)
        #expect(curve.chargeMinutes(fromSocPercent: -20, toSocPercent: 120, usableKwh: 77.4)
                == curve.chargeMinutes(fromSocPercent: 0, toSocPercent: 100, usableKwh: 77.4))
        #expect(curve.energyAddedKwh(fromSocPercent: -20, toSocPercent: 120, usableKwh: 77.4)
                == curve.energyAddedKwh(fromSocPercent: 0, toSocPercent: 100, usableKwh: 77.4))
    }
}

struct CalibrationUpdaterRegressionTests {

    @Test("zero measured energy must not ratchet the calibration down")
    func zeroEnergyIsRejected() {
        let updater = CalibrationUpdater()
        // A bad trip log / regen-only segment reports 0 kWh over real distance. The
        // old code drove ratio to the 0.3 floor and pushed the scales toward 0.7
        // permanently; it must be rejected outright.
        let result = updater.update(
            distanceKm: 50,
            speedKph: 100,
            elevationGainM: 0,
            ambientC: 20,
            actualEnergyKwh: 0
        )
        #expect(result.crrScale == 1.0)
        #expect(result.cdaScale == 1.0)
        #expect(result.fittedSampleKm == 0)
    }

    @Test("a sensible segment still calibrates")
    func sensibleSegmentCalibrates() {
        let updater = CalibrationUpdater()
        // Predicted at ~19 kWh/100 km over 50 km ≈ 9.5 kWh; feeding slightly more
        // actual energy should nudge the scales up a little.
        let result = updater.update(
            distanceKm: 50,
            speedKph: 100,
            elevationGainM: 0,
            ambientC: 20,
            actualEnergyKwh: 10.5
        )
        #expect(result.fittedSampleKm == 50)
        #expect(result.crrScale > 1.0 || result.cdaScale > 1.0)
    }

    @Test("repeated segments converge closed-loop instead of ratcheting to the 1.3 clamp")
    func closedLoopConverges() {
        let seedModel = ConsumptionModel()
        let seedEnergy = seedModel.segmentEnergyKwh(
            distanceKm: 50, speedKph: 100, elevationGainM: 0, ambientC: 20
        )
        // Car uses 10% more energy than seed at 100 km/h.
        let targetEnergy = seedEnergy * 1.10

        let updater = CalibrationUpdater()
        for _ in 0..<100 {
            updater.update(
                distanceKm: 50, speedKph: 100, elevationGainM: 0,
                ambientC: 20, actualEnergyKwh: targetEnergy
            )
        }

        let fitted = updater.current
        #expect(fitted.isApplicable)
        // Must not slam into the 1.30 upper clamp.
        #expect(fitted.cdaScale < 1.25)
        #expect(fitted.crrScale < 1.25)

        let calibratedModel = ConsumptionModel(calibration: fitted)
        let predicted = calibratedModel.segmentEnergyKwh(
            distanceKm: 50, speedKph: 100, elevationGainM: 0, ambientC: 20
        )
        #expect(abs(predicted - targetEnergy) / targetEnergy < 0.02)
    }
}
