import ActivityKit
import Foundation

/// Shared ActivityKit attributes compiled into both `IoniqTelemetry` and
/// `IoniqTelemetryWidgets` so the live telemetry payload never drifts between
/// the app and the Lock Screen / Dynamic Island extension.
public struct TelemetryActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable, Sendable {
        public var socPercent: Double
        public var rangeKm: Double
        public var isCharging: Bool
        public var powerKw: Double?
        public var chargeEtaMinutes: Int?
        public var chargeTargetSoc: Int?
        public var useImperial: Bool

        public init(
            socPercent: Double,
            rangeKm: Double,
            isCharging: Bool,
            powerKw: Double? = nil,
            chargeEtaMinutes: Int? = nil,
            chargeTargetSoc: Int? = nil,
            useImperial: Bool = false
        ) {
            self.socPercent = socPercent
            self.rangeKm = rangeKm
            self.isCharging = isCharging
            self.powerKw = powerKw
            self.chargeEtaMinutes = chargeEtaMinutes
            self.chargeTargetSoc = chargeTargetSoc
            self.useImperial = useImperial
        }
    }

    public var vehicleName: String

    public init(vehicleName: String) {
        self.vehicleName = vehicleName
    }
}
