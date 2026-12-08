import CoreDomain
import SwiftUI

/// Connection state for the OBD adapter / vehicle link.
/// Mirrors the Android dashboard status badge: Connected (green), Connecting
/// (amber), Error / Offline (red).
public enum ConnectionState: String, Sendable {
    case connected = "Connected"
    case scanning = "Scanning"
    case connecting = "Connecting"
    case initializing = "Starting"
    case error = "Error"
    case offline = "Offline"

    public var color: Color {
        switch self {
        case .connected: return .appGreen
        case .scanning, .connecting, .initializing: return .appAmber
        case .error, .offline: return .appRed
        }
    }

    public var isTransitioning: Bool {
        switch self {
        case .scanning, .connecting, .initializing: return true
        case .connected, .error, .offline: return false
        }
    }

    /// Maps the OBD stack's state onto the badge vocabulary, so every surface
    /// (dashboard, settings, CarPlay) labels the link identically.
    public init(_ obd: ObdConnectionState) {
        switch obd {
        case .connected: self = .connected
        case .scanning: self = .scanning
        case .connecting: self = .connecting
        case .initializing: self = .initializing
        case .error: self = .error
        case .disconnected: self = .offline
        }
    }
}

/// A compact pill badge showing the current connection state with a colored
/// status dot. Used on the dashboard header.
public struct ConnectionBadge: View {

    public enum Style {
        /// Standalone pill with its own surface. For use inside content.
        case pill
        /// No background — for toolbars and other chrome that already supplies one,
        /// where a pill would read as a capsule inside a capsule.
        case plain
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false

    private let state: ConnectionState
    private let style: Style
    private let onTap: (() -> Void)?

    public init(state: ConnectionState, style: Style = .pill, onTap: (() -> Void)? = nil) {
        self.state = state
        self.style = style
        self.onTap = onTap
    }

    public var body: some View {
        Group {
            if let onTap {
                Button(action: onTap) {
                    badgeContent
                }
                .buttonStyle(.plain)
                .accessibilityHint(state == .connected ? "Opens adapter settings" : "Attempts to reconnect")
            } else {
                badgeContent
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Connection: \(state.rawValue)")
        .accessibilityAddTraits(onTap != nil ? .isButton : [])
    }

    private var badgeContent: some View {
        HStack(spacing: 6) {
            ZStack {
                if state.isTransitioning && !reduceMotion {
                    Circle()
                        .fill(state.color.opacity(0.35))
                        .frame(width: 14, height: 14)
                        .scaleEffect(isPulsing ? 1.3 : 0.7)
                        .opacity(isPulsing ? 0 : 0.8)
                }
                Circle()
                    .fill(state.color)
                    .frame(width: 8, height: 8)
            }
            .frame(width: 10, height: 10)

            Text(state.rawValue)
                .font(.ioniqCaption.weight(.medium))
                .foregroundStyle(Color.appOnSurface)
                .lineLimit(1)
        }
        .padding(.horizontal, style == .pill ? 10 : 8)
        .padding(.vertical, style == .pill ? 5 : 2)
        .background {
            if style == .pill {
                Capsule().fill(Color.appSurface)
            }
        }
        .contentShape(Capsule())
        .onAppear { updatePulse() }
        .onChange(of: state.isTransitioning) { _, _ in updatePulse() }
    }

    private func updatePulse() {
        guard state.isTransitioning && !reduceMotion else {
            isPulsing = false
            return
        }
        isPulsing = false
        withAnimation(.easeOut(duration: 1.1).repeatForever(autoreverses: false)) {
            isPulsing = true
        }
    }
}

#Preview {
    VStack(spacing: 12) {
        ConnectionBadge(state: .connected)
        ConnectionBadge(state: .connecting)
        ConnectionBadge(state: .error)
        ConnectionBadge(state: .offline)
    }
    .padding()
    .background(Color.appBackground)
    .preferredColorScheme(.dark)
}
