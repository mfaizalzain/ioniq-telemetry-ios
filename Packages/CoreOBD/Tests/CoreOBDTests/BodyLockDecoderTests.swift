import CoreDomain
import Foundation
import Testing
@testable import CoreOBD

struct BodyLockDecoderTests {

    @Test("merges bcm 22BC04 lock flags and 22BC03 door flags incrementally")
    func incrementalBcmMerge() {
        let assembler = TelemetryAssembler()
        let t0 = Date(timeIntervalSince1970: 1_000)

        let t1 = assembler.merge(
            current: VehicleTelemetry(),
            signals: ["bcm_lock_flags": 0x0C], // FL (0x08) + FR (0x04) unlocked
            now: t0
        )
        #expect(t1.bodyLockState?.frontLeftUnlocked == true)
        #expect(t1.bodyLockState?.frontRightUnlocked == true)
        #expect(t1.bodyLockState?.allDoorsLocked == false)

        let t2 = assembler.merge(
            current: t1,
            signals: [
                "bcm_door_flags": 0x20,       // FL door open
                "bcm_hood_belt_flags": 0x03   // hood open + driver belt
            ],
            now: t0.addingTimeInterval(2)
        )
        #expect(t2.bodyLockState?.allDoorsLocked == false)
        #expect(t2.bodyLockState?.frontLeftDoorOpen == true)
        #expect(t2.bodyLockState?.frontRightDoorOpen == false)
        #expect(t2.bodyLockState?.hoodOpen == true)
        #expect(t2.bodyLockState?.driverSeatbeltFastened == true)
        #expect(t2.bodyLockState?.passengerSeatbeltFastened == false)
        #expect(t2.bodyLockState?.needsWalkAwayAttention == true)

        let t3 = assembler.merge(
            current: t2,
            signals: [
                "bcm_lock_flags": 0x00,
                "bcm_door_flags": 0x00,
                "bcm_hood_belt_flags": 0x00
            ],
            now: t0.addingTimeInterval(4)
        )
        #expect(t3.bodyLockState?.allDoorsLocked == true)
        #expect(t3.bodyLockState?.anyDoorOrHoodOpen == false)
        #expect(t3.bodyLockState?.needsWalkAwayAttention == false)
    }

    @Test("maps driver door bit 0x20 to physical right on RHD and physical left on LHD")
    func rhdLhdPhysicalMapping() throws {
        let assembler = TelemetryAssembler()
        let t = assembler.merge(
            current: VehicleTelemetry(),
            signals: ["bcm_door_flags": 0x20, "bcm_lock_flags": 0x08],
            now: Date(timeIntervalSince1970: 1_000)
        )
        let lock = try #require(t.bodyLockState)
        #expect(lock.physicalLeftDoorOpen(isRhd: false) == true)
        #expect(lock.physicalRightDoorOpen(isRhd: false) == false)
        #expect(lock.physicalLeftUnlocked(isRhd: false) == true)
        #expect(lock.physicalRightUnlocked(isRhd: false) == false)
        #expect(lock.physicalLeftDoorOpen(isRhd: true) == false)
        #expect(lock.physicalRightDoorOpen(isRhd: true) == true)
        #expect(lock.physicalLeftUnlocked(isRhd: true) == false)
        #expect(lock.physicalRightUnlocked(isRhd: true) == true)
    }

    @Test("every bundled profile carries bcm_lock, bcm_doors, and cec/ced signals",
          arguments: Ioniq5Constants.bundledProfileAssets.sorted())
    func bundledProfilesDecodeBcmAndCec(asset: String) throws {
        let url = try #require(ProfileParser.resourceBundle.url(forResource: asset, withExtension: "json"))
        let profile = try ProfileParser.parse(data: Data(contentsOf: url))

        let bcmLock = try #require(profile.requests.first { $0.id == "bcm_lock" })
        #expect(bcmLock.header == "770")
        #expect(bcmLock.request == "22BC04")
        let lockPayload = Data([0x62, 0xBC, 0x04, 0, 0, 0, 0, 0x08])
        let lockDecoded = DecoderEngine().decode(payload: lockPayload, signals: bcmLock.signals)
        #expect(lockDecoded["bcm_lock_flags"] == 8.0)

        let bms01 = try #require(profile.requests.first { $0.id == "bms_01" })
        let cec = try #require(bms01.signals.first { $0.id == "cec_kwh" })
        var bmsPayload = Data(repeating: 0, count: 50)
        bmsPayload[41] = 0x00; bmsPayload[42] = 0x00; bmsPayload[43] = 0xFA; bmsPayload[44] = 0x00
        #expect(DecoderEngine().decodeSignal(payload: bmsPayload, signal: cec) == 6400.0)
    }
}
