import Foundation
import Testing
@testable import CoreDomain

struct WalkAwayLockMonitorTests {

    @Test("fires once when disconnecting after parking with unlocked doors")
    func alertsOnUnlockedDisconnect() {
        var alerts: [BodyLockState] = []
        let monitor = WalkAwayLockMonitor { alerts.append($0) }
        let t0 = Date(timeIntervalSince1970: 1_000)

        monitor.onTelemetry(
            VehicleTelemetry(
                speedKph: 0,
                bodyLockState: BodyLockState(frontLeftUnlocked: true, frontRightUnlocked: true),
                connectionState: .connected
            ),
            now: t0
        )
        monitor.onTelemetry(VehicleTelemetry(connectionState: .disconnected), now: t0.addingTimeInterval(4))
        monitor.onTelemetry(VehicleTelemetry(connectionState: .disconnected), now: t0.addingTimeInterval(5))

        #expect(alerts.count == 1)
        #expect(alerts.first?.allDoorsLocked == false)
    }

    @Test("does not fire when locked before disconnect")
    func silentWhenLocked() {
        var alerts: [BodyLockState] = []
        let monitor = WalkAwayLockMonitor { alerts.append($0) }
        let t0 = Date(timeIntervalSince1970: 1_000)

        monitor.onTelemetry(
            VehicleTelemetry(
                speedKph: 0,
                bodyLockState: BodyLockState(
                    frontLeftUnlocked: false,
                    frontRightUnlocked: false,
                    frontLeftDoorOpen: false,
                    frontRightDoorOpen: false,
                    hoodOpen: false
                ),
                connectionState: .connected
            ),
            now: t0
        )
        monitor.onDisconnect(now: t0.addingTimeInterval(3))

        #expect(alerts.isEmpty)
    }

    @Test("does not fire on mid-drive dropout")
    func silentWhileDriving() {
        var alerts: [BodyLockState] = []
        let monitor = WalkAwayLockMonitor { alerts.append($0) }
        let t0 = Date(timeIntervalSince1970: 1_000)

        monitor.onTelemetry(
            VehicleTelemetry(
                speedKph: 70,
                bodyLockState: BodyLockState(frontLeftUnlocked: true, frontRightUnlocked: false),
                connectionState: .connected
            ),
            now: t0
        )
        monitor.onDisconnect(now: t0.addingTimeInterval(2))

        #expect(alerts.isEmpty)
    }

    @Test("fires when hood left open even if doors are locked")
    func alertsWhenHoodOpen() {
        var alerts: [BodyLockState] = []
        let monitor = WalkAwayLockMonitor { alerts.append($0) }
        let t0 = Date(timeIntervalSince1970: 1_000)

        monitor.onTelemetry(
            VehicleTelemetry(
                speedKph: 0,
                bodyLockState: BodyLockState(frontLeftUnlocked: false, frontRightUnlocked: false, hoodOpen: true),
                connectionState: .connected
            ),
            now: t0
        )
        monitor.onDisconnect(now: t0.addingTimeInterval(10))

        #expect(alerts.count == 1)
        #expect(alerts.first?.anyDoorOrHoodOpen == true)
    }
}
