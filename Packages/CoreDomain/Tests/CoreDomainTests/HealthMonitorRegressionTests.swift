import Foundation
import Testing
@testable import CoreDomain

struct ThermalAdvisorRegressionTests {

    @Test("freezing message can fire (order bug)")
    func freezingBranchReachable() {
        let advisor = ThermalAdvisor()
        let freezing = advisor.evaluate(telemetry: VehicleTelemetry(moduleTempsC: [-5]))
        #expect(freezing?.contains("freezing") == true)

        let cold = advisor.evaluate(telemetry: VehicleTelemetry(moduleTempsC: [5]))
        #expect(cold?.contains("cold") == true)

        let hot = advisor.evaluate(telemetry: VehicleTelemetry(moduleTempsC: [50]))
        #expect(hot?.contains("high") == true)
    }

    @Test("no temperature data returns nil")
    func noDataIsNil() {
        #expect(ThermalAdvisor().evaluate(telemetry: VehicleTelemetry()) == nil)
    }
}

struct TirePressureMonitorRegressionTests {

    private func telemetry(tires: TirePressures) -> VehicleTelemetry {
        VehicleTelemetry(tirePressuresKpa: tires)
    }

    @Test("second wheel going low does not re-alert the first")
    func noRealert() async {
        var alerts: [[(String, Int)]] = []
        let monitor = TirePressureMonitor { alerts.append($0) }

        monitor.onTelemetry(telemetry(tires: TirePressures(fl: 200, fr: 240, rl: 240, rr: 240)))
        monitor.onTelemetry(telemetry(tires: TirePressures(fl: 200, fr: 210, rl: 240, rr: 240)))

        #expect(alerts.count == 2)
        #expect(alerts[1].count == 1)
        #expect(alerts[1][0].0 == "FR")
    }

    @Test("wheel re-arms only above the hysteresis band")
    func hysteresis() {
        var alerts: [[(String, Int)]] = []
        let monitor = TirePressureMonitor { alerts.append($0) }

        monitor.onTelemetry(telemetry(tires: TirePressures(fl: 200, fr: 240, rl: 240, rr: 240)))
        // Partial recovery: still inside 220..230 hysteresis — must not re-alert.
        monitor.onTelemetry(telemetry(tires: TirePressures(fl: 215, fr: 240, rl: 240, rr: 240)))
        #expect(alerts.count == 1)

        monitor.onTelemetry(telemetry(tires: TirePressures(fl: 240, fr: 240, rl: 240, rr: 240)))
        monitor.onTelemetry(telemetry(tires: TirePressures(fl: 190, fr: 240, rl: 240, rr: 240)))
        #expect(alerts.count == 2)
    }
    @Test("zero kPa sensor reading is ignored and does not trigger false low-pressure alert")
    func zeroPressureIgnored() {
        var alerts: [[(String, Int)]] = []
        let monitor = TirePressureMonitor { alerts.append($0) }
        monitor.onTelemetry(telemetry(tires: TirePressures(fl: 0, fr: 240, rl: 240, rr: 240)))
        #expect(alerts.isEmpty)
    }
}

struct DriveMonitorSpeedCapTests {

    private func frame(fix: Fix, connected: Bool = true) -> DriveFrame {
        DriveFrame(connected: connected, rawIsCharging: false, fix: fix, now: fix.at)
    }

    @Test("near-simultaneous jitter fixes are discarded, not read as high speed")
    func speedCapped() {
        let monitor = DriveMonitor()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let start = Fix(lat: 0.0, lon: 0.0, at: t0)
        // ~33 m of jitter in 0.1 s computes to ~1200 km/h — physically impossible,
        // so it must be discarded rather than flipping the car to .driving on GPS noise.
        let jitter = Fix(lat: 0.0003, lon: 0.0, at: t0.addingTimeInterval(0.1))

        _ = monitor.onFrame(frame(fix: start))
        let decision = monitor.onFrame(frame(fix: jitter))

        #expect(decision.speedKph == 0)
    }

    @Test("out-of-order fixes are ignored without overwriting previousFix")
    func outOfOrderIgnored() {
        let monitor = DriveMonitor()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = Fix(lat: 0.0, lon: 0.0, at: t0)
        let second = Fix(lat: 0.001, lon: 0.0, at: t0.addingTimeInterval(10))
        let stale = Fix(lat: 0.005, lon: 0.0, at: t0.addingTimeInterval(5))

        _ = monitor.onFrame(frame(fix: first))
        let moving = monitor.onFrame(frame(fix: second))
        let afterStale = monitor.onFrame(frame(fix: stale))

        #expect(afterStale.speedKph == moving.speedKph)
    }

    @Test("disconnected movement does not accumulate movementEvents to start a trip on reconnect")
    func disconnectedMovementDoesNotStartTripOnReconnect() {
        let monitor = DriveMonitor()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let f0 = Fix(lat: 3.1400, lon: 101.6800, at: t0)
        let f1 = Fix(lat: 3.1420, lon: 101.6800, at: t0.addingTimeInterval(30))

        _ = monitor.onFrame(frame(fix: f0, connected: false))
        _ = monitor.onFrame(frame(fix: f1, connected: false))

        let reconnected = monitor.onFrame(frame(fix: f1, connected: true))
        #expect(reconnected.transition != .start)
        #expect(!monitor.tripActive)
    }

    @Test("a genuinely fast fix still passes through")
    func realSpeedUncapped() {
        let monitor = DriveMonitor()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let start = Fix(lat: 0.0, lon: 0.0, at: t0)
        // ~50 km in 15 minutes = 200 km/h, plausible, must not be clamped.
        let fast = Fix(lat: 0.45, lon: 0.0, at: t0.addingTimeInterval(15 * 60))

        _ = monitor.onFrame(frame(fix: start))
        let decision = monitor.onFrame(frame(fix: fast))

        #expect(decision.speedKph != nil)
        #expect(decision.speedKph! > 150)
    }
}
