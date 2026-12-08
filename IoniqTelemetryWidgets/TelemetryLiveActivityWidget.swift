import ActivityKit
import SwiftUI
import WidgetKit

/// Lock Screen, StandBy, and Dynamic Island presentation for live vehicle
/// telemetry while an OBD-II adapter is connected.
struct TelemetryLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TelemetryActivityAttributes.self) { context in
            LockScreenTelemetryView(
                vehicleName: context.attributes.vehicleName,
                state: context.state
            )
            .activityBackgroundTint(LiveActivityPalette.background)
            .activitySystemActionForegroundColor(LiveActivityPalette.accent)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: context.state.isCharging ? "bolt.fill" : "bolt.car.fill")
                            .foregroundStyle(LiveActivityPalette.statusColor(for: context.state))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(context.attributes.vehicleName)
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                            Text(context.state.isCharging ? "Charging" : "Connected")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                DynamicIslandExpandedRegion(.trailing) {
                    Text(formattedSoc(context.state.socPercent))
                        .font(.title2.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(LiveActivityPalette.statusColor(for: context.state))
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) {
                        SocProgressBar(
                            socPercent: context.state.socPercent,
                            tint: LiveActivityPalette.statusColor(for: context.state)
                        )
                        HStack {
                            Label(
                                formattedRange(km: context.state.rangeKm, imperial: context.state.useImperial),
                                systemImage: "road.lanes"
                            )
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)

                            Spacer()

                            if let etaText = formattedEta(minutes: context.state.chargeEtaMinutes, targetSoc: context.state.chargeTargetSoc) {
                                Label(etaText, systemImage: "clock.fill")
                                    .font(.caption.weight(.medium))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }

                            if let powerText = formattedPower(context.state.powerKw, isCharging: context.state.isCharging) {
                                Label(powerText, systemImage: context.state.isCharging ? "bolt.fill" : "gauge.with.dots.needle.67percent")
                                    .font(.caption.weight(.semibold))
                                    .monospacedDigit()
                                    .foregroundStyle(context.state.isCharging ? LiveActivityPalette.green : LiveActivityPalette.accent)
                            }
                        }
                    }
                    .padding(.top, 4)
                }
            } compactLeading: {
                Image(systemName: context.state.isCharging ? "bolt.fill" : "bolt.car.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(LiveActivityPalette.statusColor(for: context.state))
            } compactTrailing: {
                Text(formattedSoc(context.state.socPercent))
                    .font(.caption.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(LiveActivityPalette.statusColor(for: context.state))
            } minimal: {
                Text("\(Int(context.state.socPercent.rounded()))")
                    .font(.caption2.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(LiveActivityPalette.statusColor(for: context.state))
            }
            .keylineTint(LiveActivityPalette.statusColor(for: context.state))
        }
    }
}

// MARK: - Lock Screen / StandBy View

private struct LockScreenTelemetryView: View {
    let vehicleName: String
    let state: TelemetryActivityAttributes.ContentState

    private var statusColor: Color { LiveActivityPalette.statusColor(for: state) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: state.isCharging ? "bolt.fill" : "bolt.car.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(statusColor)

                Text(vehicleName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LiveActivityPalette.onSurface)
                    .lineLimit(1)

                Spacer(minLength: 8)

                Text(state.isCharging ? "CHARGING" : "LIVE")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(statusColor.opacity(0.18), in: Capsule())
                    .foregroundStyle(statusColor)
            }

            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(formattedSoc(state.socPercent))
                    .font(.system(size: 32, weight: .bold))
                    .monospacedDigit()
                    .foregroundStyle(LiveActivityPalette.onSurface)

                Text(formattedRange(km: state.rangeKm, imperial: state.useImperial))
                    .font(.subheadline.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(LiveActivityPalette.onSurfaceVariant)

                Spacer()

                VStack(alignment: .trailing, spacing: 2) {
                    if let powerText = formattedPower(state.powerKw, isCharging: state.isCharging) {
                        Text(powerText)
                            .font(.subheadline.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(state.isCharging ? LiveActivityPalette.green : LiveActivityPalette.accent)
                    }
                    if let etaText = formattedEta(minutes: state.chargeEtaMinutes, targetSoc: state.chargeTargetSoc) {
                        Text(etaText)
                            .font(.caption2.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(LiveActivityPalette.onSurfaceVariant)
                    }
                }
            }

            SocProgressBar(socPercent: state.socPercent, tint: statusColor)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }
}

// MARK: - Shared Components & Formatting

private struct SocProgressBar: View {
    let socPercent: Double
    let tint: Color

    private var fraction: Double {
        min(max(socPercent / 100.0, 0), 1)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(LiveActivityPalette.track)
                Capsule()
                    .fill(tint)
                    .frame(width: geo.size.width * fraction)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }
}

private enum LiveActivityPalette {
    static let background = Color(red: 0x0B / 255.0, green: 0x12 / 255.0, blue: 0x20 / 255.0)
    static let track = Color(red: 0x2C / 255.0, green: 0x37 / 255.0, blue: 0x52 / 255.0)
    static let onSurface = Color(red: 0xE4 / 255.0, green: 0xE9 / 255.0, blue: 0xF2 / 255.0)
    static let onSurfaceVariant = Color(red: 0xB9 / 255.0, green: 0xC2 / 255.0, blue: 0xD6 / 255.0)
    static let accent = Color(red: 0x17 / 255.0, green: 0xE8 / 255.0, blue: 0xC2 / 255.0)
    static let green = Color(red: 0x66 / 255.0, green: 0xBB / 255.0, blue: 0x6A / 255.0)
    static let amber = Color(red: 0xFF / 255.0, green: 0xB7 / 255.0, blue: 0x4D / 255.0)
    static let red = Color(red: 0xEF / 255.0, green: 0x53 / 255.0, blue: 0x50 / 255.0)

    static func statusColor(for state: TelemetryActivityAttributes.ContentState) -> Color {
        if state.isCharging { return green }
        if state.socPercent > 50 { return accent }
        if state.socPercent > 20 { return amber }
        return red
    }
}

private func formattedSoc(_ soc: Double) -> String {
    "\(Int(soc.rounded()))%"
}

private func formattedRange(km: Double, imperial: Bool) -> String {
    guard km > 0 else { return "—" }
    if imperial {
        return "\(Int((km * 0.621371).rounded())) mi"
    }
    return "\(Int(km.rounded())) km"
}

private func formattedPower(_ powerKw: Double?, isCharging: Bool) -> String? {
    guard let powerKw else { return nil }
    let magnitude = abs(powerKw)
    guard magnitude >= 0.5 else { return nil }
    if isCharging {
        return String(format: "+%.0f kW", magnitude)
    }
    return String(format: "%.1f kW", powerKw)
}

private func formattedEta(minutes: Int?, targetSoc: Int?) -> String? {
    guard let minutes, minutes > 0, let targetSoc else { return nil }
    let duration = minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    return "~\(duration) → \(targetSoc)%"
}
