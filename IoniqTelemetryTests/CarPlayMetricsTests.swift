import CoreDomain
import XCTest
@testable import IoniqTelemetry

/// Ports the Android 1.0.21 regression suites (`DistanceFormatTest`,
/// `ContentLimitTest`, `ChargingEstimateTest`, and the reach cases in
/// `ChargerReachTest`) to the CarPlay helpers, so the two platforms agree on the
/// cases that used to render a non-number or a confident wrong answer.
final class CarPlayMetricsTests: XCTestCase {

    // MARK: - Distances

    func testMetricDistanceKeepsKilometres() {
        XCTAssertEqual(CarPlayMetrics.formatDistance(km: 42.44, unitSystem: .metric), "42.4 km")
    }

    func testImperialDistanceConvertsToMiles() {
        // 100 km / 1.609344 = 62.137 mi
        XCTAssertEqual(CarPlayMetrics.formatDistance(km: 100, unitSystem: .imperial), "62.1 mi")
    }

    func testWholeNumberDistanceForTiles() {
        XCTAssertEqual(CarPlayMetrics.formatDistance(km: 312.7, unitSystem: .metric, decimals: 0), "313 km")
        XCTAssertEqual(CarPlayMetrics.formatDistance(km: 312.7, unitSystem: .imperial, decimals: 0), "194 mi")
    }

    func testNonFiniteDistanceIsPlaceholderNotInfinity() {
        XCTAssertEqual(CarPlayMetrics.formatDistance(km: .infinity, unitSystem: .metric), "-- km")
        XCTAssertEqual(CarPlayMetrics.formatDistance(km: .nan, unitSystem: .imperial), "-- mi")
    }

    func testConsumptionFollowsUnitSystem() {
        XCTAssertEqual(CarPlayMetrics.formatConsumption(kwhPer100Km: 16.5, unitSystem: .metric), "16.5 kWh/100 km")
        // 62.1371 / 16.5 = 3.766 mi/kWh
        XCTAssertEqual(CarPlayMetrics.formatConsumption(kwhPer100Km: 16.5, unitSystem: .imperial), "3.8 mi/kWh")
        XCTAssertEqual(CarPlayMetrics.formatConsumption(kwhPer100Km: 0, unitSystem: .metric), "--")
    }

    // MARK: - Range

    func testRangeFromUsablePack() throws {
        // 50% of a 77.4 kWh pack at 16 kWh/100 km = 241.875 km
        let km = CarPlayMetrics.estimatedRangeKm(
            socPercent: 50, usableKwh: 77.4, consumptionKwhPer100Km: 16)
        XCTAssertEqual(try XCTUnwrap(km), 241.875, accuracy: 0.001)
    }

    func testZeroPackHasNoRangeRatherThanInfinity() {
        XCTAssertNil(CarPlayMetrics.estimatedRangeKm(
            socPercent: 50, usableKwh: 0, consumptionKwhPer100Km: 16))
        XCTAssertNil(CarPlayMetrics.estimatedRangeKm(
            socPercent: 50, usableKwh: -1, consumptionKwhPer100Km: 16))
    }

    func testUnusableConsumptionOrSocHasNoRange() {
        XCTAssertNil(CarPlayMetrics.estimatedRangeKm(
            socPercent: 50, usableKwh: 77.4, consumptionKwhPer100Km: 0))
        XCTAssertNil(CarPlayMetrics.estimatedRangeKm(
            socPercent: nil, usableKwh: 77.4, consumptionKwhPer100Km: 16))
        XCTAssertNil(CarPlayMetrics.estimatedRangeKm(
            socPercent: .nan, usableKwh: 77.4, consumptionKwhPer100Km: 16))
    }

    // MARK: - Arrival SOC / reach

    func testArrivalSocSubtractsEnergyUsed() throws {
        // 50 km at 16 kWh/100 km = 8 kWh of 77.4 kWh ≈ 10.3% of the pack
        let arrival = CarPlayMetrics.arrivalSocPercent(
            socPercent: 80, driveKm: 50, usableKwh: 77.4, consumptionKwhPer100Km: 16)
        XCTAssertEqual(try XCTUnwrap(arrival), 69.66, accuracy: 0.05)
    }

    func testArrivalSocIsNilRatherThanNegativeInfinityForClearedPack() {
        // The bug this guards: usableKwh 0 produced -infinity, which ranked as a
        // confident "out of range" instead of "unknown".
        XCTAssertNil(CarPlayMetrics.arrivalSocPercent(
            socPercent: 80, driveKm: 50, usableKwh: 0, consumptionKwhPer100Km: 16))
        XCTAssertNil(CarPlayMetrics.arrivalSocPercent(
            socPercent: 80, driveKm: 50, usableKwh: 77.4, consumptionKwhPer100Km: 0))
        XCTAssertNil(CarPlayMetrics.arrivalSocPercent(
            socPercent: nil, driveKm: 50, usableKwh: 77.4, consumptionKwhPer100Km: 16))
        XCTAssertNil(CarPlayMetrics.arrivalSocPercent(
            socPercent: 80, driveKm: .nan, usableKwh: 77.4, consumptionKwhPer100Km: 16))
    }

    func testArrivalSocCanGoNegativeWhenGenuinelyOutOfRange() throws {
        // A real overshoot stays a number: the charger is reachable-negative, not unknown.
        let arrival = CarPlayMetrics.arrivalSocPercent(
            socPercent: 10, driveKm: 400, usableKwh: 77.4, consumptionKwhPer100Km: 16)
        XCTAssertLessThan(try XCTUnwrap(arrival), 0)
    }

    // MARK: - Charge forecast

    func testNotChargingIsItsOwnLabel() {
        XCTAssertEqual(
            CarPlayMetrics.chargeTimeLabel(
                socPercent: 40, powerKw: 50, usableKwh: 77.4,
                isCharging: false, targetSocPercent: 80, reachedLabel: "Reached"),
            "Not charging")
    }

    func testUnknownSocIsNotReportedAsReached() {
        XCTAssertEqual(
            CarPlayMetrics.chargeTimeLabel(
                socPercent: nil, powerKw: 50, usableKwh: 77.4,
                isCharging: true, targetSocPercent: 80, reachedLabel: "Reached"),
            CarPlayMetrics.chargeTimeUnknown)
    }

    func testNegligiblePowerIsUnknownNotReached() {
        // AC idle draw / handshake in progress.
        XCTAssertEqual(
            CarPlayMetrics.chargeTimeLabel(
                socPercent: 40, powerKw: 0.4, usableKwh: 77.4,
                isCharging: true, targetSocPercent: 80, reachedLabel: "Reached"),
            CarPlayMetrics.chargeTimeUnknown)
    }

    func testAtOrAboveTargetShowsReachedLabel() {
        XCTAssertEqual(
            CarPlayMetrics.chargeTimeLabel(
                socPercent: 82, powerKw: 50, usableKwh: 77.4,
                isCharging: true, targetSocPercent: 80, reachedLabel: "Reached"),
            "Reached")
        XCTAssertEqual(
            CarPlayMetrics.chargeTimeLabel(
                socPercent: 100, powerKw: 12, usableKwh: 77.4,
                isCharging: true, targetSocPercent: 100, reachedLabel: "Full"),
            "Full")
    }

    func testForecastMinutesAreLinearAtCurrentRate() throws {
        // 40% of 77.4 kWh = 30.96 kWh, at 50 kW ≈ 37 minutes.
        let minutes = CarPlayMetrics.chargeMinutes(
            socPercent: 40, powerKw: 50, usableKwh: 77.4,
            isCharging: true, targetSocPercent: 80)
        XCTAssertEqual(try XCTUnwrap(minutes), 37)
    }

    func testZeroPackSizeGivesNoForecast() {
        XCTAssertNil(CarPlayMetrics.chargeMinutes(
            socPercent: 40, powerKw: 50, usableKwh: 0,
            isCharging: true, targetSocPercent: 80))
    }

    // MARK: - Template limits

    func testHostReportedZeroFallsBackInsteadOfBlankingTheScreen() {
        // `take(0)` would render an empty template with nothing explaining why.
        XCTAssertEqual(CarPlayLimits.usableLimit(0, fallback: 6), 6)
        XCTAssertEqual(CarPlayLimits.usableLimit(-1, fallback: 6), 6)
        XCTAssertEqual(CarPlayLimits.usableLimit(nil, fallback: 6), 6)
        XCTAssertEqual(CarPlayLimits.usableLimit(3, fallback: 6), 3)
    }

    func testClampKeepsOrderAndDropsOverflow() {
        let items = Array(1...15)
        let clamped = CarPlayLimits.clamp(items, to: CarPlayLimits.informationItemLimit)
        XCTAssertEqual(clamped.count, 10)
        XCTAssertEqual(clamped.first, 1)
        XCTAssertEqual(clamped.last, 10)

        let pointsOfInterest = Array(1...20)
        XCTAssertEqual(
            CarPlayLimits.clamp(pointsOfInterest, to: CarPlayLimits.pointOfInterestLimit).count,
            12)
    }

    func testClampWithUnusableLimitKeepsEverything() {
        // A cap of 0 from the platform must not silently delete the whole screen.
        XCTAssertEqual(CarPlayLimits.clamp([1, 2, 3], to: 0), [1, 2, 3])
    }
}