import Foundation

// MARK: - VehicleTelemetry

public struct VehicleTelemetry: Sendable, Equatable {
    public var timestamp: Date
    public var socBms: Float?
    public var socDisplay: Float?
    public var soh: Float?
    public var packVoltage: Float?
    public var packCurrent: Float?
    public var powerKw: Float?
    public var cellVoltMin: Float?
    public var cellVoltMax: Float?
    public var cellVoltMinNo: Int?
    public var cellVoltMaxNo: Int?
    public var cellVoltDelta: Float?
    public var cumulativeEnergyChargedKwh: Float?
    public var cumulativeEnergyDischargedKwh: Float?
    public var moduleTempsC: [Int]
    public var inletTempC: Int?
    public var ambientTempC: Int?
    public var cabinTempC: Int?
    public var setTempC: Float?
    public var speedKph: Float?
    public var odometerKm: Int?
    public var auxVoltage: Float?
    public var tirePressuresKpa: TirePressures?
    public var tireTempsC: TireTemperatures?
    public var bodyLockState: BodyLockState?
    public var isCharging: Bool
    public var chargeType: ChargeType?
    public var connectionState: ObdConnectionState

    public init(
        timestamp: Date = Date(),
        socBms: Float? = nil,
        socDisplay: Float? = nil,
        soh: Float? = nil,
        packVoltage: Float? = nil,
        packCurrent: Float? = nil,
        powerKw: Float? = nil,
        cellVoltMin: Float? = nil,
        cellVoltMax: Float? = nil,
        cellVoltMinNo: Int? = nil,
        cellVoltMaxNo: Int? = nil,
        cellVoltDelta: Float? = nil,
        cumulativeEnergyChargedKwh: Float? = nil,
        cumulativeEnergyDischargedKwh: Float? = nil,
        moduleTempsC: [Int] = [],
        inletTempC: Int? = nil,
        ambientTempC: Int? = nil,
        cabinTempC: Int? = nil,
        setTempC: Float? = nil,
        speedKph: Float? = nil,
        odometerKm: Int? = nil,
        auxVoltage: Float? = nil,
        tirePressuresKpa: TirePressures? = nil,
        tireTempsC: TireTemperatures? = nil,
        bodyLockState: BodyLockState? = nil,
        isCharging: Bool = false,
        chargeType: ChargeType? = nil,
        connectionState: ObdConnectionState = .disconnected
    ) {
        self.timestamp = timestamp
        self.socBms = socBms
        self.socDisplay = socDisplay
        self.soh = soh
        self.packVoltage = packVoltage
        self.packCurrent = packCurrent
        self.powerKw = powerKw
        self.cellVoltMin = cellVoltMin
        self.cellVoltMax = cellVoltMax
        self.cellVoltMinNo = cellVoltMinNo
        self.cellVoltMaxNo = cellVoltMaxNo
        self.cellVoltDelta = cellVoltDelta
        self.cumulativeEnergyChargedKwh = cumulativeEnergyChargedKwh
        self.cumulativeEnergyDischargedKwh = cumulativeEnergyDischargedKwh
        self.moduleTempsC = moduleTempsC
        self.inletTempC = inletTempC
        self.ambientTempC = ambientTempC
        self.cabinTempC = cabinTempC
        self.setTempC = setTempC
        self.speedKph = speedKph
        self.odometerKm = odometerKm
        self.auxVoltage = auxVoltage
        self.tirePressuresKpa = tirePressuresKpa
        self.tireTempsC = tireTempsC
        self.bodyLockState = bodyLockState
        self.isCharging = isCharging
        self.chargeType = chargeType
        self.connectionState = connectionState
    }
}

// MARK: - Tire Data

public struct TirePressures: Sendable, Equatable {
    public var fl: Float
    public var fr: Float
    public var rl: Float
    public var rr: Float

    public init(fl: Float, fr: Float, rl: Float, rr: Float) {
        self.fl = fl
        self.fr = fr
        self.rl = rl
        self.rr = rr
    }
}

public struct TireTemperatures: Sendable, Equatable {
    public var fl: Float
    public var fr: Float
    public var rl: Float
    public var rr: Float

    public init(fl: Float, fr: Float, rl: Float, rr: Float) {
        self.fl = fl
        self.fr = fr
        self.rl = rl
        self.rr = rr
    }
}

// MARK: - Body Lock & Doors (BCM 0x770)

/// Read-only body lock & door states decoded from the IGPM/BCM ECU (0x770).
/// Mirrors Android's `BodyLockState` in `VehicleTelemetry.kt`.
public struct BodyLockState: Sendable, Equatable {
    public var frontLeftUnlocked: Bool?
    public var frontRightUnlocked: Bool?
    public var frontLeftDoorOpen: Bool?
    public var frontRightDoorOpen: Bool?
    public var hoodOpen: Bool?
    public var driverSeatbeltFastened: Bool?
    public var passengerSeatbeltFastened: Bool?

    public init(
        frontLeftUnlocked: Bool? = nil,
        frontRightUnlocked: Bool? = nil,
        frontLeftDoorOpen: Bool? = nil,
        frontRightDoorOpen: Bool? = nil,
        hoodOpen: Bool? = nil,
        driverSeatbeltFastened: Bool? = nil,
        passengerSeatbeltFastened: Bool? = nil
    ) {
        self.frontLeftUnlocked = frontLeftUnlocked
        self.frontRightUnlocked = frontRightUnlocked
        self.frontLeftDoorOpen = frontLeftDoorOpen
        self.frontRightDoorOpen = frontRightDoorOpen
        self.hoodOpen = hoodOpen
        self.driverSeatbeltFastened = driverSeatbeltFastened
        self.passengerSeatbeltFastened = passengerSeatbeltFastened
    }

    /// True only when lock flags were decoded and neither front door is unlocked.
    public var allDoorsLocked: Bool? {
        if frontLeftUnlocked == nil && frontRightUnlocked == nil { return nil }
        return frontLeftUnlocked != true && frontRightUnlocked != true
    }

    /// True when any monitored door or the hood is open.
    public var anyDoorOrHoodOpen: Bool {
        frontLeftDoorOpen == true || frontRightDoorOpen == true || hoodOpen == true
    }

    /// True when walking away deserves an alert (unlocked or a door/hood left open).
    public var needsWalkAwayAttention: Bool {
        allDoorsLocked == false || anyDoorOrHoodOpen
    }

    // HKMC BCM 22BC03/22BC04 bits encode Driver vs Passenger rather than physical Left vs Right:
    // on LHD cars Driver is on the left; on RHD cars (MY, SG, UK, AU, JP, …) Driver is on the right.
    public var driverUnlocked: Bool? { frontLeftUnlocked }
    public var passengerUnlocked: Bool? { frontRightUnlocked }
    public var driverDoorOpen: Bool? { frontLeftDoorOpen }
    public var passengerDoorOpen: Bool? { frontRightDoorOpen }

    public func physicalLeftDoorOpen(isRhd: Bool) -> Bool? { isRhd ? passengerDoorOpen : driverDoorOpen }
    public func physicalRightDoorOpen(isRhd: Bool) -> Bool? { isRhd ? driverDoorOpen : passengerDoorOpen }
    public func physicalLeftUnlocked(isRhd: Bool) -> Bool? { isRhd ? passengerUnlocked : driverUnlocked }
    public func physicalRightUnlocked(isRhd: Bool) -> Bool? { isRhd ? driverUnlocked : passengerUnlocked }
    public func physicalLeftBeltFastened(isRhd: Bool) -> Bool? { isRhd ? passengerSeatbeltFastened : driverSeatbeltFastened }
    public func physicalRightBeltFastened(isRhd: Bool) -> Bool? { isRhd ? driverSeatbeltFastened : passengerSeatbeltFastened }
}

// MARK: - Enums

public enum ChargeType: String, Sendable, CaseIterable {
    case ac = "AC"
    case dc = "DC"
    case none = "NONE"
}

public enum ObdConnectionState: String, Sendable, CaseIterable {
    case disconnected = "DISCONNECTED"
    case scanning = "SCANNING"
    case connecting = "CONNECTING"
    case initializing = "INITIALIZING"
    case connected = "CONNECTED"
    case error = "ERROR"
}
