import Foundation
import CoreDomain

/// Folds decoded signal maps into the running VehicleTelemetry snapshot.
public final class TelemetryAssembler: Sendable {

    public func merge(current: VehicleTelemetry, signals: [String: Double], now: Date) -> VehicleTelemetry {
        var t = current
        t.timestamp = now
        t.connectionState = .connected

        if let v = signals["soc_bms"] { t.socBms = Float(v) }
        if let v = signals["soc_display"] { t.socDisplay = Float(v) }
        if let v = signals["soh"] { t.soh = Float(v) }
        if let v = signals["pack_voltage"] { t.packVoltage = Float(v) }
        if let v = signals["pack_current"] { t.packCurrent = Float(v) }
        if let v = signals["cell_volt_max"] { t.cellVoltMax = Float(v) }
        if let v = signals["cell_volt_min"] { t.cellVoltMin = Float(v) }
        if let v = signals["cell_volt_max_no"] { t.cellVoltMaxNo = Int(v) }
        if let v = signals["cell_volt_min_no"] { t.cellVoltMinNo = Int(v) }
        if let v = signals["cec_kwh"] { t.cumulativeEnergyChargedKwh = Float(v) }
        if let v = signals["ced_kwh"] { t.cumulativeEnergyDischargedKwh = Float(v) }
        if let v = signals["aux_voltage"] { t.auxVoltage = Float(v) }
        if let v = signals["speed_kph"] { t.speedKph = Float(v) }
        if let v = signals["ambient_temp"] { t.ambientTempC = Int(v) }
        if let v = signals["cabin_temp"] { t.cabinTempC = Int(v) }
        if let v = signals["set_temp"] { t.setTempC = Float(v) }
        if let v = signals["inlet_temp"] { t.inletTempC = Int(v) }
        if let v = signals["odometer_km"] { t.odometerKm = Int(v) }

        // IGPM / BCM (0x770): bitmasks from 22BC04 (lock flags) and 22BC03 (door/hood/seatbelt).
        // Decoded as plain 0..255 bytes so DecoderEngine stays arithmetic-only, and merged
        // incrementally so one BCM frame never wipes fields from the other.
        let lockFlags = signals["bcm_lock_flags"].map { Int($0) }
        let doorFlags = signals["bcm_door_flags"].map { Int($0) }
        let hoodBeltFlags = signals["bcm_hood_belt_flags"].map { Int($0) }
        if lockFlags != nil || doorFlags != nil || hoodBeltFlags != nil {
            var lock = t.bodyLockState ?? BodyLockState()
            if let f = lockFlags {
                lock.frontLeftUnlocked = (f & 0x08) != 0
                lock.frontRightUnlocked = (f & 0x04) != 0
            }
            if let f = doorFlags {
                lock.frontLeftDoorOpen = (f & 0x20) != 0
                lock.frontRightDoorOpen = (f & 0x10) != 0
            }
            if let f = hoodBeltFlags {
                lock.hoodOpen = (f & 0x01) != 0
                lock.driverSeatbeltFastened = (f & 0x02) != 0
                lock.passengerSeatbeltFastened = (f & 0x04) != 0
            }
            t.bodyLockState = lock
        }

        if let tempMax = signals["temp_max"]?.intValue, let tempMin = signals["temp_min"]?.intValue {
            t.moduleTempsC = [tempMin, tempMax]
        }

        if let v = t.packVoltage, let i = t.packCurrent {
            t.powerKw = v * i / 1000.0
        }

        if let cMax = t.cellVoltMax, let cMin = t.cellVoltMin {
            t.cellVoltDelta = cMax - cMin
        }

        if let fl = signals["tire_fl"], let fr = signals["tire_fr"],
           let rl = signals["tire_rl"], let rr = signals["tire_rr"] {
            t.tirePressuresKpa = TirePressures(
                fl: Float(fl), fr: Float(fr), rl: Float(rl), rr: Float(rr)
            )
        }

        if let tfl = signals["tire_fl_temp"], let tfr = signals["tire_fr_temp"],
           let trl = signals["tire_rl_temp"], let trr = signals["tire_rr_temp"] {
            t.tireTempsC = TireTemperatures(
                fl: Float(tfl), fr: Float(tfr), rl: Float(trl), rr: Float(trr)
            )
        }

        // Charging vs regen detection.
        // Both push positive current into the pack — the difference is whether
        // the car is stationary. Regen happens while moving; charging while parked.
        // Without GPS (speed may be nil), fall back to pack current alone:
        // charging always has steady positive current; regen oscillates between
        // negative (accelerating) and positive (coasting/regen).
        if let current = t.packCurrent {
            let isStationary = (t.speedKph ?? 0) < 1.0
            // Charging: stationary + positive current.
            let charging = isStationary && current > 1.0
            t.isCharging = charging

            if !charging {
                t.chargeType = ChargeType.none
            } else if abs(current) > 60.0 {
                t.chargeType = .dc
            } else {
                t.chargeType = .ac
            }
        }

        return t
    }
}

private extension Double {
    var intValue: Int { Int(self) }
}
