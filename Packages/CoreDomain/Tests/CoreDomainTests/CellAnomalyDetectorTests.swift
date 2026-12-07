import Foundation
import Testing
@testable import CoreDomain

struct CellAnomalyDetectorTests {

    private let detector = CellAnomalyDetector()

    @Test("nil cell delta is not anomalous")
    func nilDelta() {
        let telemetry = VehicleTelemetry(cellVoltDelta: nil)
        #expect(!detector.isAnomalous(telemetry: telemetry))
        #expect(detector.describe(telemetry: telemetry) == nil)
    }

    @Test("normal voltage delta (<= 50 mV) is not anomalous")
    func normalDelta() {
        for deltaV: Float in [0.0, 0.02, 0.05] {
            let telemetry = VehicleTelemetry(cellVoltDelta: deltaV)
            #expect(!detector.isAnomalous(telemetry: telemetry))
            #expect(detector.describe(telemetry: telemetry) == nil)
        }
    }

    @Test("elevated voltage delta (50..100 mV) is detected and formatted in mV")
    func elevatedDelta() {
        let telemetry = VehicleTelemetry(cellVoltDelta: 0.06)
        #expect(detector.isAnomalous(telemetry: telemetry))
        let description = detector.describe(telemetry: telemetry)
        #expect(description == "Elevated cell delta (60 mV)")
    }

    @Test("critical voltage delta (> 100 mV) is detected and formatted in mV")
    func criticalDelta() {
        let telemetry = VehicleTelemetry(cellVoltDelta: 0.12)
        #expect(detector.isAnomalous(telemetry: telemetry))
        let description = detector.describe(telemetry: telemetry)
        #expect(description == "Critical cell imbalance detected (120 mV)")
    }
}

struct GeohashTests {

    @Test("coveringPrefixes covers large boxes without skipping intermediate cells and includes max edges")
    func coveringPrefixesLargeBox() {
        let prefixes = Geohash.coveringPrefixes(
            minLat: 3.0, minLon: 101.0, maxLat: 5.0, maxLon: 103.0, precision: 4
        )
        // Corners and interior points must all be covered.
        let mustContain = [
            Geohash.encode(lat: 3.0, lon: 101.0, precision: 4),
            Geohash.encode(lat: 5.0, lon: 103.0, precision: 4),
            Geohash.encode(lat: 4.0, lon: 102.0, precision: 4),
            Geohash.encode(lat: 3.5, lon: 101.5, precision: 4),
            Geohash.encode(lat: 4.99, lon: 102.99, precision: 4),
        ]
        for expected in mustContain {
            #expect(prefixes.contains(expected), "Missing prefix \(expected)")
        }
    }

    @Test("legacy profile IDs resolve consistently across Ioniq5Constants APIs")
    func legacyProfileResolution() {
        #expect(Ioniq5Constants.resolveVehicleId("ioniq5_2021_72kwh") == "ioniq5_2022_72")
        #expect(Ioniq5Constants.usableKwhForProfile("ioniq5_2021_72kwh") == 72.6)
        #expect(Ioniq5Constants.vehicleNameFor("ioniq5_2021_72kwh") == "IONIQ 5")
        #expect(Ioniq5Constants.decoderProfileAsset(for: "ioniq5_2021_72kwh") == "ioniq5_2022_77kwh")
        #expect(Ioniq5Constants.obdProfileIdFor("ioniq5_2021_72kwh") == "ioniq5_2022_72kwh")

        #expect(Ioniq5Constants.usableKwhForProfile("ioniq5_63kwh") == 63.0)
        #expect(Ioniq5Constants.vehicleNameFor("ioniq5_63kwh") == "IONIQ 6")
        #expect(Ioniq5Constants.decoderProfileAsset(for: "ioniq5_63kwh") == "ioniq6_77kwh")
        #expect(Ioniq5Constants.obdProfileIdFor("ioniq5_63kwh") == "ioniq6_63kwh")
    }
}
