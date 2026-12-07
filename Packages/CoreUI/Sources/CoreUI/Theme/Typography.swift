import SwiftUI

/// Typography matching the Android IoniqTypography scale
/// (core-ui/.../theme/Theme.kt), built on Material 3 defaults with
/// SemiBold display/headline/title tweaks for glanceable in-car reading.
public extension Font {
    /// Large dashboard values (e.g. SOC percentage). Scales with Dynamic Type.
    static let ioniqDisplay = Font.system(.largeTitle, design: .default, weight: .bold)

    /// Screen titles / section headers. Material headlineSmall, SemiBold.
    static let ioniqHeadline = Font.system(.title2, design: .default, weight: .semibold)

    /// Card titles. Material titleLarge, SemiBold.
    static let ioniqTitle = Font.system(.title3, design: .default, weight: .semibold)

    /// Smaller titles / list headers. Material titleMedium, Medium.
    static let ioniqTitleMedium = Font.system(.headline, design: .default, weight: .medium)

    /// Primary body text. Material bodyLarge.
    static let ioniqBody = Font.system(.body, design: .default, weight: .regular)

    /// Secondary body text. Material bodyMedium.
    static let ioniqBodyMedium = Font.system(.subheadline, design: .default, weight: .regular)

    /// Captions, stat labels, timestamps. Material labelSmall/bodySmall.
    static let ioniqCaption = Font.system(.caption, design: .default, weight: .regular)

    /// Uppercase pill badges and tile labels. Material labelLarge, Medium.
    static let ioniqLabel = Font.system(.footnote, design: .default, weight: .medium)
}

public extension View {
    /// Uppercase stat-label styling used on dashboard tiles (letter-spaced caption).
    func ioniqStatLabel() -> some View {
        self
            .font(.ioniqCaption.weight(.medium))
            .tracking(0.5)
            .textCase(.uppercase)
    }
}
