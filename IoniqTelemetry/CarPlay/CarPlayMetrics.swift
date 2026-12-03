import CarPlay
import CoreDomain
import Foundation

/// Pure formatting and forecast helpers for the CarPlay surfaces.
///
/// These mirror `auto/DistanceFormat.kt`, `auto/ChargerReach.kt` and
/// `auto/ChargingEstimate.kt` on the Android side, and exist as plain functions
/// for the same reason they do there: every branch — unplugged, SOC unknown,
/// rate too low to forecast, already at target, a pack size that is really "no
/// profile" — has to be testable without a template or a head unit.
///
/// They are `enum`-namespaced rather than free functions so a call site reads
/// as `CarPlayMetrics.formatDistance(…)` instead of an unqualified `formatDistance`
/// that collides with the phone screens' own helpers.
enum CarPlayMetrics {

    /// Metres in a statute mile, matching the conversion the phone screens use
    /// (`DashboardViewModel.kmToMiles`) so both surfaces quote the same number.
    static let kmPerMile = 1.609344

    // MARK: - Distances

    /// A distance in the driver's chosen unit system.
    ///
    /// Every head-unit surface that quotes a distance has to honour the
    /// preference: the status template used to append a hardcoded " km", so an
    /// imperial driver was told a metric figure on the one screen they read while
    /// driving.
    ///
    /// A non-finite input renders as `--`, not as `inf km` or `nan mi`.
    static func formatDistance(
        km: Double,
        unitSystem: UnitSystem,
        decimals: Int = 1
    ) -> String {
        let unit = unitSystem == .imperial ? "mi" : "km"
        guard km.isFinite else { return "-- \(unit)" }
        let value = unitSystem == .imperial ? km / kmPerMile : km
        return String(format: "%.\(decimals)f %@", value, unit)
    }

    /// Consumption in the driver's unit system: kWh/100 km, or mi/kWh when
    /// imperial — the same two figures the phone's dashboard shows.
    static func formatConsumption(kwhPer100Km: Double, unitSystem: UnitSystem) -> String {
        guard kwhPer100Km.isFinite, kwhPer100Km > 0 else { return "--" }
        return unitSystem == .imperial
            ? String(format: "%.1f mi/kWh", 62.1371 / kwhPer100Km)
            : String(format: "%.1f kWh/100 km", kwhPer100Km)
    }

    // MARK: - Range and reach

    /// Range remaining at `socPercent` of a `usableKwh` pack, in km, or nil when
    /// the inputs cannot support an answer.
    ///
    /// A pack size of zero or less is not a real pack — it is an unresolved
    /// profile or a custom override that was cleared — and dividing by it yields
    /// ±Infinity, which used to render as a "range" on the status template. Nil
    /// (rendered `--`) is the honest answer; Android collapses the same cases to
    /// 0 km for the same reason, and neither may propagate a non-number to the UI.
    static func estimatedRangeKm(
        socPercent: Float?,
        usableKwh: Double,
        consumptionKwhPer100Km: Double
    ) -> Double? {
        guard let socPercent, socPercent.isFinite else { return nil }
        guard usableKwh.isFinite, usableKwh > 0 else { return nil }
        guard consumptionKwhPer100Km.isFinite, consumptionKwhPer100Km > 0 else { return nil }
        let km = Double(socPercent) / 100 * usableKwh / consumptionKwhPer100Km * 100
        return km.isFinite ? max(km, 0) : nil
    }

    /// SOC on arrival after `driveKm`, or nil when the inputs cannot support a
    /// call.
    ///
    /// Nil means "unknown", which `rankChargers` turns into `Reach.unknown` — the
    /// honest verdict. Dividing by a cleared pack size instead produced
    /// `-infinity`, which came out as the very confident "out of range".
    static func arrivalSocPercent(
        socPercent: Float?,
        driveKm: Double,
        usableKwh: Double,
        consumptionKwhPer100Km: Double
    ) -> Float? {
        guard let socPercent, socPercent.isFinite else { return nil }
        guard usableKwh.isFinite, usableKwh > 0 else { return nil }
        guard consumptionKwhPer100Km.isFinite, consumptionKwhPer100Km > 0 else { return nil }
        guard driveKm.isFinite, driveKm >= 0 else { return nil }

        let kwhNeeded = driveKm / 100 * consumptionKwhPer100Km
        let arrival = Double(socPercent) - (kwhNeeded / usableKwh * 100)
        return arrival.isFinite ? Float(arrival) : nil
    }

    // MARK: - Charging forecast

    /// Below this the car is not meaningfully taking a charge: the handshake is
    /// still negotiating, or the reading is AC idle draw. Forecasting from such a
    /// rate produced absurd hour counts.
    static let minMeaningfulChargeKw: Float = 1

    /// Shown when there is no honest forecast to give.
    static let chargeTimeUnknown = "--"

    /// Minutes from `socPercent` to `targetSocPercent` of `usableKwh` at
    /// `powerKw`, or nil when no forecast is possible. Nil means "no data",
    /// never "already done".
    static func chargeMinutes(
        socPercent: Float?,
        powerKw: Float?,
        usableKwh: Double,
        isCharging: Bool,
        targetSocPercent: Float
    ) -> Int? {
        guard isCharging else { return nil }
        guard let soc = socPercent, soc.isFinite else { return nil }
        if soc >= targetSocPercent { return 0 }
        guard let power = powerKw, power.isFinite, power > minMeaningfulChargeKw else { return nil }
        guard usableKwh.isFinite, usableKwh > 0 else { return nil }

        let minutes = Double(targetSocPercent - soc) / 100 * usableKwh / Double(power) * 60
        guard minutes.isFinite, minutes >= 0, minutes < Double(Int.max) else { return nil }
        return Int(minutes)
    }

    /// Row text for a "time to x%" row.
    ///
    /// The three outcomes stay distinct: still charging (`N min`), already at or
    /// past the target (`reachedLabel`), nothing to report (`--`). Collapsing the
    /// failures into one label is how a parked car with no OBD reading ends up
    /// claiming to be fully charged.
    static func chargeTimeLabel(
        socPercent: Float?,
        powerKw: Float?,
        usableKwh: Double,
        isCharging: Bool,
        targetSocPercent: Float,
        reachedLabel: String
    ) -> String {
        guard isCharging else { return "Not charging" }
        guard let soc = socPercent, soc.isFinite else { return chargeTimeUnknown }
        if soc >= targetSocPercent { return reachedLabel }
        guard let minutes = chargeMinutes(
            socPercent: soc,
            powerKw: powerKw,
            usableKwh: usableKwh,
            isCharging: true,
            targetSocPercent: targetSocPercent
        ) else { return chargeTimeUnknown }
        return "\(minutes) min"
    }
}

/// Documented template caps, and a limit that is always safe to slice with.
///
/// CarPlay does not fail loudly when a template is over its limit — the host
/// drops the overflow, so the symptom is data that silently never appears rather
/// than an error. The Android side needed the same guard for a host that reported
/// a limit of 0 (and a −1 "unlimited" sentinel); the equivalent here is a
/// non-positive answer from a system constant, which must never be taken
/// literally as `take(0)`.
enum CarPlayLimits {

    /// `CPInformationTemplate` keeps the first 10 items and the first 3 actions
    /// (documented on the class; there is no runtime query for these).
    static let informationItemLimit = 10
    static let informationActionLimit = 3

    /// `CPPointOfInterestTemplate` caps the points it will draw; sending more is
    /// dropped silently.
    static let pointOfInterestLimit = 12

    /// A limit that is safe to slice with: anything non-positive means "the
    /// platform did not say", and the documented fallback is used instead.
    static func usableLimit(_ raw: Int?, fallback: Int) -> Int {
        guard let raw, raw > 0 else { return fallback }
        return raw
    }

    /// Prefix helper so call sites read the same way on both platforms. A
    /// non-positive limit keeps everything: deleting the whole screen is worse
    /// than showing too much, and the host drops any genuine overflow itself.
    static func clamp<T>(_ items: [T], to limit: Int) -> [T] {
        guard limit > 0 else { return items }
        return Array(items.prefix(limit))
    }
}
