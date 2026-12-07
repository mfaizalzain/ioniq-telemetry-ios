import SwiftUI

/// Pure, testable layout calculations for adaptive iPhone & iPhone Duo screens.
///
/// iPhone Duo geometry reference:
/// - Outer display (closed): 466×678 pt, compact width → 2 metric columns, single-column tabs.
/// - Inner display (portrait): 626×890 pt, regular/regular → 3 metric columns, two-column tabs.
/// - Inner display (landscape / tent): 890×626 pt, regular/regular → 4 metric columns, two-column tabs.
public enum AdaptiveLayout {

    /// Readability cap for single-column grouped forms/lists (e.g., Settings) on wide displays.
    public static let settingsMaxWidth: CGFloat = 600

    /// Minimum horizontal width at which two-column card layouts activate when regular width.
    public static let twoColumnMinWidth: CGFloat = 580

    /// Returns the number of flexible grid columns that fit cleanly inside `width`.
    ///
    /// Defaults (`minimum: 175`, `spacing: 8`, `minColumns: 2`, `maxColumns: 4`) map the
    /// standard and iPhone Duo widths as:
    /// - 393 pt (iPhone) / 466 pt (Duo outer) → 2 columns
    /// - 626 pt (Duo inner portrait) → 3 columns
    /// - 890 pt (Duo inner landscape) → 4 columns
    public static func columns(
        for width: CGFloat,
        minimum: CGFloat = 175,
        spacing: CGFloat = 8,
        minColumns: Int = 2,
        maxColumns: Int = 4
    ) -> Int {
        guard width.isFinite, width > 0, minimum > 0 else { return minColumns }
        let raw = Int(floor((width + spacing) / (minimum + spacing)))
        return min(max(raw, minColumns), maxColumns)
    }

    /// True when the container is wide enough and in regular horizontal size class to split
    /// cards into two side-by-side columns (iPhone Duo inner display / Split View).
    public static func usesTwoColumns(
        horizontalSizeClass: UserInterfaceSizeClass?,
        width: CGFloat
    ) -> Bool {
        horizontalSizeClass == .regular && width >= twoColumnMinWidth
    }

    /// Computes the horizontal column gap needed to keep two-column content clear of a
    /// foldable device's vertical division crease (if present).
    public static func divisionGap(
        divisionWidths: [CGFloat],
        fallback: CGFloat = 16,
        margin: CGFloat = 12
    ) -> CGFloat {
        let widest = divisionWidths.filter { $0.isFinite && $0 > 0 }.max() ?? 0
        guard widest > 0 else { return fallback }
        return max(fallback, widest + margin * 2)
    }
}

/// Adaptive metric tile grid that resizes live across fold/unfold transitions without
/// wrapping content in a layout-altering `GeometryReader`.
public struct AdaptiveMetricsGrid<Content: View>: View {
    private let minimumItemWidth: CGFloat
    private let spacing: CGFloat
    private let minColumns: Int
    private let maxColumns: Int
    private let content: () -> Content

    @State private var containerWidth: CGFloat = 0

    public init(
        minimumItemWidth: CGFloat = 175,
        spacing: CGFloat = 8,
        minColumns: Int = 2,
        maxColumns: Int = 4,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.minimumItemWidth = minimumItemWidth
        self.spacing = spacing
        self.minColumns = minColumns
        self.maxColumns = maxColumns
        self.content = content
    }

    private var columnCount: Int {
        AdaptiveLayout.columns(
            for: containerWidth,
            minimum: minimumItemWidth,
            spacing: spacing,
            minColumns: minColumns,
            maxColumns: maxColumns
        )
    }

    public var body: some View {
        let columns = Array(
            repeating: GridItem(.flexible(), spacing: spacing),
            count: columnCount
        )
        LazyVGrid(columns: columns, spacing: spacing) {
            content()
        }
        .measureWidth { width in
            if abs(width - containerWidth) > 1 {
                containerWidth = width
            }
        }
    }
}

private struct WidthPreferenceKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        let next = nextValue()
        if next > 0 { value = next }
    }
}

public extension View {
    /// Measures a view's live width using `onGeometryChange` on iOS 18+ (zero extra layout
    /// pass across fold transitions) with a background `GeometryReader` fallback on iOS 17.
    @ViewBuilder
    func measureWidth(_ onChange: @escaping (CGFloat) -> Void) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            self.onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                onChange(newWidth)
            }
        } else {
            self
                .background(
                    GeometryReader { proxy in
                        Color.clear.preference(key: WidthPreferenceKey.self, value: proxy.size.width)
                    }
                )
                .onPreferenceChange(WidthPreferenceKey.self, perform: onChange)
        }
    }

    /// Opts a view's toolbar out of vertical side-bar stacking on iOS 27.1+ Duo layouts
    /// where a single compact status/action badge reads more cleanly horizontally.
    @ViewBuilder
    func duoHorizontalToolbar() -> some View {
        #if compiler(>=6.4) && os(iOS)
        if #available(iOS 27.1, *) {
            self.toolbarVerticalBehavior(.disabled)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Reports the width of any vertical fold division region on iOS 27.1+ devices (including
    /// inactive fold bands when open, so split columns stay symmetrically clear of the crease).
    @ViewBuilder
    func measureDuoDivisionGap(fallback: CGFloat = 16, _ onChange: @escaping (CGFloat) -> Void) -> some View {
        #if compiler(>=6.4) && os(iOS)
        if #available(iOS 27.1, *) {
            self.onGeometryChange(for: CGFloat.self) { proxy in
                let regions = proxy.reservedRegions(kind: .division, options: .includeInactive)
                let widths = regions.compactMap { region -> CGFloat? in
                    // Only vertical creases split horizontal columns (height > width).
                    region.frame.height > region.frame.width ? region.frame.width : nil
                }
                return AdaptiveLayout.divisionGap(divisionWidths: widths, fallback: fallback)
            } action: { newGap in
                onChange(newGap)
            }
        } else {
            self
        }
        #else
        self
        #endif
    }
}
