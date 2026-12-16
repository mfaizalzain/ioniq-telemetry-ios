import CoreDomain
import CoreUI
import SwiftUI

struct DashboardView: View {
    @Environment(AppServices.self) private var services
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @AppStorage(DisplayPreferences.keepScreenAwakeKey) private var keepScreenAwake = false
    @State private var viewModel: DashboardViewModel?
    @State private var showAiAssistant = false
    @State private var contentWidth: CGFloat = 0
    @State private var divisionGap: CGFloat = 16
    @Binding var selectedTab: AppTab

    init(selectedTab: Binding<AppTab>) {
        _selectedTab = selectedTab
    }
    var body: some View {
        NavigationStack {
            Group {
                if let viewModel {
                    // Nothing has ever arrived from an adapter, so every tile would
                    // be an em dash with no hint as to why. The Trips tab already
                    // explains itself when empty; this one should too.
                    if !viewModel.hasData && !viewModel.hasEverReceivedData {
                        NotConnectedView { selectedTab = .settings }
                    } else {
                        content(viewModel)
                    }
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(Color.appBackground)
            // The vehicle is the title: the tab bar already says "Dashboard", and a
            // separate in-content header repeated both.
            .navigationTitle(viewModel?.vehicleName ?? "")
            .toolbar {
                if let viewModel {
                    ToolbarItem(placement: .topBarTrailing) {
                        HStack(spacing: 12) {
                            Button {
                                showAiAssistant = true
                            } label: {
                                Image(systemName: "sparkles")
                                    .foregroundStyle(Color.appAccent)
                            }
                            .accessibilityLabel("AI Assistant")

                            ConnectionBadge(state: ConnectionState(viewModel.connectionState), style: .plain) {
                                handleConnectionTap(viewModel)
                            }
                        }
                    }
                }
            }
            .duoHorizontalToolbar()
            .sheet(isPresented: $showAiAssistant) {
                if let viewModel {
                    NavigationStack {
                        AiAssistantChatView(viewModel: viewModel)
                            .padding(.vertical, 8)
                            .background(Color.appBackground)
                            .navigationTitle("AI Assistant")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button("Done") { showAiAssistant = false }
                                }
                            }
                    }
                }
            }
        }
        .task {
            if viewModel == nil { viewModel = DashboardViewModel(services: services) }
            viewModel?.refreshTrips()
            updateIdleTimer()
        }
        .onAppear { updateIdleTimer() }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
        .onChange(of: keepScreenAwake) { _, _ in updateIdleTimer() }
        .onChange(of: viewModel?.hasData) { _, _ in updateIdleTimer() }
        .sensoryFeedback(.success, trigger: viewModel?.connectionState) { old, new in
            old != .connected && new == .connected
        }
    }

    private func handleConnectionTap(_ viewModel: DashboardViewModel) {
        if !viewModel.hasData && viewModel.hasSavedAdapter {
            Task { await viewModel.reconnectSavedAdapter() }
        } else {
            selectedTab = .settings
        }
    }

    private func updateIdleTimer() {
        UIApplication.shared.isIdleTimerDisabled = keepScreenAwake && (viewModel?.hasData == true)
    }

    private func content(_ viewModel: DashboardViewModel) -> some View {
        let twoColumn = AdaptiveLayout.usesTwoColumns(
            horizontalSizeClass: horizontalSizeClass,
            width: contentWidth
        )
        return ScrollView {
            LazyVStack(spacing: 16) {
                // Readings survive the adapter dropping, which is useful — but only
                // if it is clear they are a snapshot rather than live.
                if !viewModel.hasData {
                    StaleDataBanner(
                        lastUpdated: viewModel.lastUpdatedText,
                        hasSavedAdapter: viewModel.hasSavedAdapter,
                        isConnecting: viewModel.isReconnecting || ConnectionState(viewModel.connectionState).isTransitioning,
                        onAction: { handleConnectionTap(viewModel) }
                    )
                }

                if twoColumn {
                    // iPhone Duo inner display (626×890 portrait / 890×626 landscape):
                    // hero + advisories on the leading side, live metrics + tires on the trailing side.
                    HStack(alignment: .top, spacing: max(0, divisionGap - 16)) {
                        VStack(spacing: 16) {
                            heroAndAlertsColumn(viewModel)
                        }
                        .frame(maxWidth: .infinity, alignment: .top)

                        VStack(spacing: 16) {
                            MetricTilesGrid(viewModel: viewModel)
                            TirePressureVisualizerCard(viewModel: viewModel)
                            VehicleSecurityCard(
                                telemetry: viewModel.telemetry,
                                isRhd: viewModel.driveSide.isRhd,
                                onToggleDriveSide: { viewModel.toggleDriveSide() }
                            )
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                    }

                    HStack(alignment: .top, spacing: max(0, divisionGap - 16)) {
                        VStack(spacing: 16) {
                            aiDigestCard(viewModel)
                        }
                        .frame(maxWidth: .infinity, alignment: .top)

                        VStack(spacing: 16) {
                            if viewModel.hasData {
                                BatteryHealthReportView(viewModel: viewModel)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .top)
                    }
                } else {
                    heroAndAlertsColumn(viewModel)
                    MetricTilesGrid(viewModel: viewModel)
                    TirePressureVisualizerCard(viewModel: viewModel)
                    VehicleSecurityCard(
                        telemetry: viewModel.telemetry,
                        isRhd: viewModel.driveSide.isRhd,
                        onToggleDriveSide: { viewModel.toggleDriveSide() }
                    )
                    aiDigestCard(viewModel)
                    if viewModel.hasData {
                        BatteryHealthReportView(viewModel: viewModel)
                    }
                }
            }
            .padding(.vertical)
        }
        .measureWidth { width in
            if abs(width - contentWidth) > 1 { contentWidth = width }
        }
        .measureDuoDivisionGap(fallback: 16) { gap in
            if abs(gap - divisionGap) > 1 { divisionGap = gap }
        }
    }

    @ViewBuilder
    private func heroAndAlertsColumn(_ viewModel: DashboardViewModel) -> some View {
        BatteryHeroCard(viewModel: viewModel)

        // Thermal tip — separate card below hero, only when relevant
        if let tip = viewModel.thermalTip {
            ThermalTipCard(tip: tip, viewModel: viewModel)
        }

        // DC fast charge curve card
        if viewModel.isDcCharging {
            ChargeCurveCard(telemetry: viewModel.telemetry)
        }

        // Safety alert banners
        DashboardAlertBanners(viewModel: viewModel)

        // "Since Charge" trip row — shown only when trip data is available
        if viewModel.hasTripData {
            TripStatRow(viewModel: viewModel)
        }
    }

    private func aiDigestCard(_ viewModel: DashboardViewModel) -> some View {
        AIDigestSection(
            isPro: viewModel.isPro,
            aiKey: viewModel.aiKey,
            aiProvider: viewModel.aiProvider,
            aiFeaturesEnabled: viewModel.aiFeaturesEnabled,
            vehicleName: viewModel.vehicleName,
            trips: viewModel.recentTrips
        )
    }
}

// MARK: - Disconnected states

private struct NotConnectedView: View {
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "cable.connector.slash")
                .font(.system(size: 56))
                .foregroundStyle(.tertiary)
            Text("No Adapter Connected")
                .font(.title2.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Plug an OBD-II adapter into your car's port and pair it to see live battery, power and tyre data here.")
                .font(.body)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Button("Set Up Adapter", action: onOpenSettings)
                .buttonStyle(.borderedProminent)
                .tint(Color.appAccent)
                .foregroundStyle(Color.appOnAccent)
                .padding(.top, 4)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}

private struct StaleDataBanner: View {
    let lastUpdated: String
    let hasSavedAdapter: Bool
    let isConnecting: Bool
    let onAction: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(Color.appAmber)
            VStack(alignment: .leading, spacing: 1) {
                Text("Adapter disconnected")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.appAmber)
                Text("Showing the last reading, \(lastUpdated).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Button(action: onAction) {
                if isConnecting {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(hasSavedAdapter ? "Reconnect" : "Set Up")
                        .font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(Color.appAccent)
            .foregroundStyle(Color.appOnAccent)
            .disabled(isConnecting)
        }
        .padding(12)
        .background(Color.appSurfaceVariant, in: RoundedRectangle(cornerRadius: .cornerSmall))
        .padding(.horizontal)
    }
}

// MARK: - Battery Hero Card

struct BatteryHeroCard: View {
    let viewModel: DashboardViewModel
    @ScaledMetric(relativeTo: .largeTitle) private var socFontSize: CGFloat = 52
    @ScaledMetric(relativeTo: .title2) private var percentFontSize: CGFloat = 26
    @ScaledMetric(relativeTo: .caption2) private var bmsFontSize: CGFloat = 11

    private var socPercent: Float? { viewModel.socPercent }
    private var fillFraction: Float { min(max((socPercent ?? 0) / 100, 0), 1) }
    private var fillColor: Color {
        guard let soc = socPercent else { return .appGreen }
        if soc > 50 { return Color.appGreen }
        if soc > 20 { return Color.appAmber }
        return Color.appRed
    }


    /// SOC percentage, plus the raw BMS figure when it disagrees with the display.
    private var socReadout: some View {
        HStack(alignment: .firstTextBaseline, spacing: 1) {
            Text(socPercent.map { String(format: "%.0f", $0) } ?? "—")
                .font(.system(size: socFontSize, weight: .bold))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.25), value: socPercent.map { Int($0.rounded()) })
                .tracking(-1.5)
            Text("%")
                .font(.system(size: percentFontSize, weight: .medium))
                .foregroundStyle(.secondary)
            // BMS raw SOC — only when it differs from displayed SOC
            if let bms = viewModel.telemetry.socBms, let display = socPercent, abs(bms - display) > 0.4 {
                Text("BMS \(String(format: "%.1f", bms))%")
                    .font(.system(size: bmsFontSize, weight: .regular))
                    .monospacedDigit()
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 4)
            }
        }
    }

    /// Estimated remaining range. Single line by contract — the pill is a capsule,
    /// and a wrapped capsule reads as a blob rather than a badge.
    @ViewBuilder
    private var rangePill: some View {
        if let range = viewModel.rangeText {
            HStack(spacing: 4) {
                Image(systemName: "bolt.car.fill")
                    .font(.caption2)
                    .imageScale(.small)
                Text(range)
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.snappy(duration: 0.25), value: range)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(fillColor.opacity(0.15))
            .foregroundStyle(fillColor)
            .clipShape(Capsule())
        }
    }

    private var accessibilityValueText: String {
        guard let soc = socPercent else { return "No data" }
        var value = "\(Int(soc.rounded())) percent"
        if let range = viewModel.rangeAccessibilityText { value += ", \(range)" }
        return value
    }

    var body: some View {
        VStack(spacing: 10) {
            // The range pill shares the readout's line only while both genuinely
            // fit. A longer string or an accessibility text size used to squeeze it
            // into a three-line blob overlapping its own icon, so the fallback
            // stacks it under the readout instead of compressing either one.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 1) {
                    socReadout
                    Spacer(minLength: 8)
                    rangePill
                }
                VStack(alignment: .leading, spacing: 8) {
                    socReadout
                    rangePill
                }
            }
            .foregroundStyle(Color.appOnSurface)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("State of charge")
            .accessibilityValue(accessibilityValueText)

            if viewModel.telemetry.isCharging {
                ChargingChip(viewModel: viewModel)
            }
        }
        // maxWidth belongs out here, not on either `ViewThatFits` branch: inside, a
        // greedy child always reports that it fits and the fallback never triggers.
        // Without it the stacked branch hugs its content and the card narrows.
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
        // SOC fill — width tracks SOC, drawn behind the readout. A GeometryReader
        // wrapping the card would have no intrinsic height and collapse it, so the
        // measurement happens in the background layer, which inherits the card's
        // own size instead of dictating it. The negative inset lets the fill bleed
        // under `cardStyle`'s content padding to the card edge, where the card's
        // own clip shape trims it.
        .background {
            GeometryReader { geo in
                Rectangle()
                    .fill(fillColor.opacity(0.18))
                    .frame(width: geo.size.width * CGFloat(fillFraction))
                    .animation(.easeOut(duration: 0.8), value: fillFraction)
            }
            .padding(-CardLevel.hero.contentInset)
        }
        .cardStyle(.hero)
    }
}

private struct ChargingChip: View {
    let viewModel: DashboardViewModel

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "bolt.fill")
            Text(viewModel.telemetry.chargeType?.rawValue ?? "Charging")
            if let power = viewModel.telemetry.powerKw {
                Text(String(format: "%.1f kW", abs(power)))
                    .fontWeight(.semibold)
            }
        }
        .font(.caption)
        .foregroundStyle(Color.appGreen)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.appGreen.opacity(0.15))
        .clipShape(Capsule())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Thermal Tip Card

/// Battery thermal status — extracted from the hero card into its own secondary
/// card so the hero focuses on SOC and range.
private struct ThermalTipCard: View {
    let tip: String
    let viewModel: DashboardViewModel
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    expanded.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "thermometer.medium")
                        .foregroundStyle(Color.appAmber)
                    Text("Battery Temperature")
                        .font(.subheadline.weight(.medium))
                    if let temp = viewModel.packTempC {
                        Text(viewModel.temperature(Float(temp)))
                            .font(.caption.weight(.semibold))
                    }
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if expanded {
                Text(tip)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            }
        }
        .cardStyle(.secondary)
    }
}

// MARK: - Since Charge Trip Row

private struct TripStatRow: View {
    let viewModel: DashboardViewModel

    var body: some View {
        HStack(spacing: 16) {
            Label(viewModel.tripDistanceText, systemImage: "arrow.triangle.swap")
            Divider()
                .frame(height: 14)
            Label(viewModel.tripEnergyText, systemImage: "bolt")
            if let duration = viewModel.tripDurationText {
                Divider()
                    .frame(height: 14)
                Label(duration, systemImage: "clock")
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.appSurfaceVariant.opacity(0.4), in: RoundedRectangle(cornerRadius: .cornerSmall))
        .padding(.horizontal)
    }
}

// MARK: - Alert Banners

private struct DashboardAlertBanners: View {
    let viewModel: DashboardViewModel

    private var telemetry: VehicleTelemetry { viewModel.telemetry }

    private static let cellDeltaWarningV: Float = 0.030
    private static let cellDeltaAlertV: Float = 0.050
    private static let packTempWarmC: Int = 45
    private static let packTempHotC: Int = 55
    private static let auxVoltageLow: Float = 12.0

    private var maxModuleTemp: Int? {
        telemetry.moduleTempsC.max()
    }

    var body: some View {
        let banners = buildAlerts()

        if !banners.isEmpty {
            VStack(spacing: 8) {
                ForEach(banners) { banner in
                    AlertBannerRow(alert: banner)
                }
            }
            .padding(.horizontal)
        }
    }

    fileprivate struct AlertBanner: Identifiable {
        let id: String
        let icon: String
        let title: String
        let message: String
        let isCritical: Bool
    }

    private func buildAlerts() -> [AlertBanner] {
        var alerts: [AlertBanner] = []

        // Cell voltage delta
        if let delta = telemetry.cellVoltDelta {
            if delta >= Self.cellDeltaAlertV {
                alerts.append(AlertBanner(
                    id: "cell_delta_critical",
                    icon: "exclamationmark.triangle.fill",
                    title: "Cell Voltage Imbalance",
                    message: "Delta: \(String(format: "%.0f", delta * 1000)) mV — service recommended above \(String(format: "%.0f", Self.cellDeltaWarningV * 1000)) mV",
                    isCritical: true
                ))
            } else if delta > Self.cellDeltaWarningV {
                alerts.append(AlertBanner(
                    id: "cell_delta_warning",
                    icon: "exclamationmark.triangle.fill",
                    title: "Cell Voltage Imbalance",
                    message: "Delta: \(String(format: "%.0f", delta * 1000)) mV — service recommended above \(String(format: "%.0f", Self.cellDeltaWarningV * 1000)) mV",
                    isCritical: false
                ))
            }
        }

        // Pack temperature
        if let maxTemp = maxModuleTemp {
            let formattedTemp = viewModel.temperature(Float(maxTemp))
            if maxTemp >= Self.packTempHotC {
                alerts.append(AlertBanner(
                    id: "pack_temp_hot",
                    icon: "thermometer.sun.fill",
                    title: "Battery Temperature Critical",
                    message: "Pack at \(formattedTemp) — maximum operating temperature exceeded",
                    isCritical: true
                ))
            } else if maxTemp >= Self.packTempWarmC {
                alerts.append(AlertBanner(
                    id: "pack_temp_warm",
                    icon: "thermometer.medium",
                    title: "Battery Temperature Elevated",
                    message: "Pack at \(formattedTemp)",
                    isCritical: false
                ))
            }
        }

        // Low 12V aux voltage
        if let aux = telemetry.auxVoltage, aux < Self.auxVoltageLow {
            alerts.append(AlertBanner(
                id: "aux_low",
                icon: "battery.25percent",
                title: "12V Battery Low",
                message: "\(String(format: "%.1f", aux)) V — may not start",
                isCritical: true
            ))
        }

        // BCM Door / Hood Open or Left Unlocked (0x770)
        if let lock = telemetry.bodyLockState {
            let isStationary = (telemetry.speedKph ?? 0) < 3
            if lock.anyDoorOrHoodOpen {
                alerts.append(AlertBanner(
                    id: "bcm_door_open",
                    icon: "car.side.door.open.fill",
                    title: "Door or Hood Open",
                    message: "A door or the hood is reporting open on the BCM.",
                    isCritical: true
                ))
            } else if viewModel.connectionState != .connected && isStationary && lock.allDoorsLocked == false {
                alerts.append(AlertBanner(
                    id: "bcm_unlocked",
                    icon: "lock.open.fill",
                    title: "Last Seen Unlocked",
                    message: "Your Ioniq disconnected while the doors were unlocked.",
                    isCritical: false
                ))
            }
        }

        return alerts
    }
}

private struct AlertBannerRow: View {
    let alert: DashboardAlertBanners.AlertBanner

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: alert.icon)
                .font(.body)
            VStack(alignment: .leading, spacing: 1) {
                Text(alert.title)
                    .font(.subheadline.weight(.medium))
                Text(alert.message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .foregroundStyle(alert.isCritical ? Color.appRed : Color.appAmber)
        .padding(12)
        .background(
            (alert.isCritical ? Color.appRed : Color.appAmber).opacity(0.08),
            in: RoundedRectangle(cornerRadius: .cornerSmall)
        )
        .animation(.easeInOut, value: alert.id)
    }
}

// MARK: - Doors & Locks 2D Cabin Visualizer (BCM 0x770)

private struct VehicleSecurityCard: View {
    let telemetry: VehicleTelemetry
    let isRhd: Bool
    let onToggleDriveSide: () -> Void

    var body: some View {
        if let lock = telemetry.bodyLockState {
            let locked = lock.allDoorsLocked
            let openWarning = lock.anyDoorOrHoodOpen
            let statusColor: Color = {
                if openWarning { return .appRed }
                if locked == true { return .appGreen }
                if locked == false { return .appAmber }
                return .secondary
            }()
            let statusText: String = {
                if lock.hoodOpen == true { return "Hood Open" }
                if openWarning { return "Door Open" }
                if locked == true { return "Locked" }
                if locked == false { return "Unlocked" }
                return "Checking…"
            }()

            let leftDoorOpen = lock.physicalLeftDoorOpen(isRhd: isRhd)
            let rightDoorOpen = lock.physicalRightDoorOpen(isRhd: isRhd)
            let leftUnlocked = lock.physicalLeftUnlocked(isRhd: isRhd)
            let rightUnlocked = lock.physicalRightUnlocked(isRhd: isRhd)
            let leftBelt = lock.physicalLeftBeltFastened(isRhd: isRhd)
            let rightBelt = lock.physicalRightBeltFastened(isRhd: isRhd)

            let leftRoleLabel = isRhd ? "Passenger" : "Driver"
            let rightRoleLabel = isRhd ? "Driver" : "Passenger"
            let leftBeltLabel = isRhd ? "Pass. Belt" : "Driver Belt"
            let rightBeltLabel = isRhd ? "Driver Belt" : "Pass. Belt"

            VStack(spacing: 14) {
                HStack {
                    Image(systemName: locked == true ? "lock.fill" : "lock.open.fill")
                        .font(.ioniqCaption)
                        .foregroundStyle(statusColor)
                    Text("DOORS & LOCKS")
                        .font(.ioniqCaption.weight(.medium))
                        .ioniqStatLabel()
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button {
                        onToggleDriveSide()
                    } label: {
                        Text(isRhd ? "RHD" : "LHD")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color.appSurface.opacity(0.75), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Switch steering side, currently \(isRhd ? "right-hand drive" : "left-hand drive")")

                    Text(statusText)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(statusColor.opacity(0.16), in: Capsule())
                }

                HStack(spacing: 10) {
                    VStack(spacing: 8) {
                        securityChip(
                            label: leftRoleLabel,
                            value: doorSummary(open: leftDoorOpen, unlocked: leftUnlocked),
                            color: doorColor(open: leftDoorOpen, unlocked: leftUnlocked)
                        )
                        securityChip(
                            label: leftBeltLabel,
                            value: beltSummary(leftBelt),
                            color: leftBelt == true ? .appGreen : .secondary
                        )
                    }
                    .frame(maxWidth: .infinity)

                    ZStack {
                        topDownCabinCanvas(
                            leftDoorOpen: leftDoorOpen,
                            leftUnlocked: leftUnlocked,
                            rightDoorOpen: rightDoorOpen,
                            rightUnlocked: rightUnlocked,
                            hoodOpen: lock.hoodOpen
                        )
                        .frame(width: 82, height: 128)
                        Image(systemName: locked == true ? "lock.fill" : "lock.open.fill")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(statusColor)
                            .frame(width: 28, height: 28)
                            .background(statusColor.opacity(0.18), in: Circle())
                    }

                    VStack(spacing: 8) {
                        securityChip(
                            label: rightRoleLabel,
                            value: doorSummary(open: rightDoorOpen, unlocked: rightUnlocked),
                            color: doorColor(open: rightDoorOpen, unlocked: rightUnlocked)
                        )
                        securityChip(
                            label: rightBeltLabel,
                            value: beltSummary(rightBelt),
                            color: rightBelt == true ? .appGreen : .secondary
                        )
                    }
                    .frame(maxWidth: .infinity)
                }

                HStack {
                    let hoodColor: Color = lock.hoodOpen == true ? .appRed : (lock.hoodOpen == false ? .appGreen : .secondary)
                    Text("Hood: \(hoodSummary(lock.hoodOpen))")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(hoodColor)
                    Spacer()
                    if let cec = telemetry.cumulativeEnergyChargedKwh,
                       let ced = telemetry.cumulativeEnergyDischargedKwh {
                        Text(String(format: "CEC %.0f · CED %.0f kWh", cec, ced))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.appSurface.opacity(0.6), in: RoundedRectangle(cornerRadius: .cornerSmall))
            }
            .cardStyle(.primary)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Doors and locks: \(statusText)")
        }
    }

    private func topDownCabinCanvas(
        leftDoorOpen: Bool?,
        leftUnlocked: Bool?,
        rightDoorOpen: Bool?,
        rightUnlocked: Bool?,
        hoodOpen: Bool?
    ) -> some View {
        Canvas { context, size in
            let w = size.width
            let h = size.height
            let bodyRect = CGRect(x: w * 0.22, y: h * 0.08, width: w * 0.56, height: h * 0.84)
            let bodyPath = Path(roundedRect: bodyRect, cornerRadius: bodyRect.width * 0.32)

            context.fill(bodyPath, with: .color(Color.appSurface.opacity(0.75)))
            context.stroke(bodyPath, with: .color(Color.appOutline.opacity(0.65)), lineWidth: 1.8)

            // Windshield & rear glass
            let frontGlass = Path(
                roundedRect: CGRect(
                    x: bodyRect.minX + bodyRect.width * 0.14,
                    y: bodyRect.minY + bodyRect.height * 0.20,
                    width: bodyRect.width * 0.72,
                    height: bodyRect.height * 0.15
                ),
                cornerRadius: 5
            )
            let rearGlass = Path(
                roundedRect: CGRect(
                    x: bodyRect.minX + bodyRect.width * 0.16,
                    y: bodyRect.minY + bodyRect.height * 0.72,
                    width: bodyRect.width * 0.68,
                    height: bodyRect.height * 0.11
                ),
                cornerRadius: 4
            )
            context.fill(frontGlass, with: .color(Color.appOutline.opacity(0.25)))
            context.fill(rearGlass, with: .color(Color.appOutline.opacity(0.20)))

            // Hood accent bar
            let hoodColor: Color = hoodOpen == true ? .appRed : (hoodOpen == false ? .appGreen.opacity(0.65) : .secondary.opacity(0.35))
            var hoodLine = Path()
            hoodLine.move(to: CGPoint(x: bodyRect.minX + bodyRect.width * 0.22, y: bodyRect.minY + 5))
            hoodLine.addLine(to: CGPoint(x: bodyRect.minX + bodyRect.width * 0.78, y: bodyRect.minY + 5))
            context.stroke(hoodLine, with: .color(hoodColor), style: StrokeStyle(lineWidth: hoodOpen == true ? 3.5 : 2, lineCap: .round))

            // Physical Left door wing
            let flColor = doorColor(open: leftDoorOpen, unlocked: leftUnlocked)
            var flPath = Path()
            flPath.move(to: CGPoint(x: bodyRect.minX, y: bodyRect.minY + bodyRect.height * 0.30))
            flPath.addLine(to: CGPoint(
                x: leftDoorOpen == true ? w * 0.04 : bodyRect.minX - 3,
                y: bodyRect.minY + bodyRect.height * 0.49
            ))
            context.stroke(flPath, with: .color(flColor), style: StrokeStyle(lineWidth: leftDoorOpen == true ? 3.5 : 2.5, lineCap: .round))

            // Physical Right door wing
            let frColor = doorColor(open: rightDoorOpen, unlocked: rightUnlocked)
            var frPath = Path()
            frPath.move(to: CGPoint(x: bodyRect.maxX, y: bodyRect.minY + bodyRect.height * 0.30))
            frPath.addLine(to: CGPoint(
                x: rightDoorOpen == true ? w * 0.96 : bodyRect.maxX + 3,
                y: bodyRect.minY + bodyRect.height * 0.49
            ))
            context.stroke(frPath, with: .color(frColor), style: StrokeStyle(lineWidth: rightDoorOpen == true ? 3.5 : 2.5, lineCap: .round))
        }
    }

    private func doorColor(open: Bool?, unlocked: Bool?) -> Color {
        if open == true { return .appRed }
        if unlocked == true { return .appAmber }
        if unlocked == false || open == false { return .appGreen }
        return .secondary
    }

    private func doorSummary(open: Bool?, unlocked: Bool?) -> String {
        if open == true { return "Open" }
        if unlocked == true { return "Unlocked" }
        if unlocked == false { return "Locked" }
        if open == false { return "Closed" }
        return "—"
    }

    private func hoodSummary(_ open: Bool?) -> String {
        if open == true { return "Open" }
        if open == false { return "Closed" }
        return "—"
    }

    private func beltSummary(_ fastened: Bool?) -> String {
        if fastened == true { return "Fastened" }
        if fastened == false { return "Unbuckled" }
        return "—"
    }

    private func securityChip(label: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(color)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.appSurface.opacity(0.65), in: RoundedRectangle(cornerRadius: .cornerSmall))
    }
}

// MARK: - Charge Curve Card

private struct ChargeCurveCard: View {
    let telemetry: VehicleTelemetry

    /// E-GMP 800V DC fast charge taper curve (SOC % → power kW) on a 350 kW charger.
    private static let curvePoints: [(soc: Float, kw: Float)] = [
        (10, 180), (20, 230), (30, 235), (40, 210),
        (50, 180), (60, 150), (70, 120), (80, 80),
    ]
    private static let minSoc: Float = 10
    private static let maxSoc: Float = 80
    private static let maxPower: Float = 250

    private var socPercent: Float? { telemetry.socDisplay ?? telemetry.socBms }

    var body: some View {
        VStack(spacing: 8) {
            // Header
            HStack {
                Image(systemName: "bolt.batteryblock.fill")
                    .font(.ioniqCaption)
                Text("DC CHARGE CURVE")
                    .font(.ioniqCaption.weight(.medium))
                    .ioniqStatLabel()
                Spacer()
                if let power = telemetry.powerKw {
                    Text(String(format: "%.1f kW", abs(power)))
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .animation(.snappy(duration: 0.25), value: Int((abs(power) * 10).rounded()))
                        .foregroundStyle(Color.appGreen)
                }
            }
            .foregroundStyle(.secondary)

            // Graph area
            Canvas { context, size in
                let chartRect = CGRect(
                    x: 28, y: 8,
                    width: max(size.width - 44, 100),
                    height: size.height - 24
                )

                guard chartRect.width > 0, chartRect.height > 0 else { return }

                // --- Grid lines ---
                let gridColor = Color.appOutline.opacity(0.25)
                let gridPath = Path { p in
                    // Horizontal grid at power levels
                    for kw in stride(from: 0, through: 250, by: 50) {
                        let y = chartRect.maxY - (CGFloat(kw) / CGFloat(Self.maxPower)) * chartRect.height
                        p.move(to: CGPoint(x: chartRect.minX, y: y))
                        p.addLine(to: CGPoint(x: chartRect.maxX, y: y))
                    }
                }
                context.stroke(gridPath, with: .color(gridColor), style: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))

                // --- Y-axis labels ---
                let labelFont = Font.system(size: 9, design: .monospaced).weight(.regular)
                let labelColor = Color.secondary
                for kw in stride(from: 0, through: 250, by: 50) {
                    let y = chartRect.maxY - (CGFloat(kw) / CGFloat(Self.maxPower)) * chartRect.height
                    context.draw(
                        Text("\(kw)").font(labelFont).foregroundStyle(labelColor),
                        at: CGPoint(x: chartRect.minX - 4, y: y),
                        anchor: .trailing
                    )
                }

                // --- X-axis labels (SOC) ---
                for soc in stride(from: 10, through: 80, by: 10) {
                    let socF = CGFloat(soc)
                    let x = chartRect.minX + (socF - CGFloat(Self.minSoc)) / CGFloat(Self.maxSoc - Self.minSoc) * chartRect.width
                    context.draw(
                        Text("\(soc)%").font(labelFont).foregroundStyle(labelColor),
                        at: CGPoint(x: x, y: chartRect.maxY + 4),
                        anchor: .top
                    )
                }

                // --- Background fill under curve ---
                if let currentSoc = socPercent, currentSoc >= Self.minSoc {
                    let clipSoc = min(currentSoc, Self.maxSoc)
                    let fillPath = Path { p in
                        let pointsUpTo = Self.curvePoints.filter { $0.soc <= clipSoc }
                        guard let first = pointsUpTo.first else { return }
                        let startX = chartRect.minX + (CGFloat(first.soc - Self.minSoc) / CGFloat(Self.maxSoc - Self.minSoc)) * chartRect.width
                        p.move(to: CGPoint(x: startX, y: chartRect.maxY))
                        for point in pointsUpTo {
                            let px = chartRect.minX + (CGFloat(point.soc - Self.minSoc) / CGFloat(Self.maxSoc - Self.minSoc)) * chartRect.width
                            let py = chartRect.maxY - (CGFloat(point.kw) / CGFloat(Self.maxPower)) * chartRect.height
                            p.addLine(to: CGPoint(x: px, y: py))
                        }
                        // Close back to bottom
                        let lastX = chartRect.minX + (CGFloat(clipSoc - Self.minSoc) / CGFloat(Self.maxSoc - Self.minSoc)) * chartRect.width
                        p.addLine(to: CGPoint(x: lastX, y: chartRect.maxY))
                        p.closeSubpath()
                    }
                    context.fill(fillPath, with: .color(Color.appGreen.opacity(0.15)))
                }

                // --- Curve line ---
                let curvePath = Path { p in
                    guard let first = Self.curvePoints.first else { return }
                    let startX = chartRect.minX + (CGFloat(first.soc - Self.minSoc) / CGFloat(Self.maxSoc - Self.minSoc)) * chartRect.width
                    let startY = chartRect.maxY - (CGFloat(first.kw) / CGFloat(Self.maxPower)) * chartRect.height
                    p.move(to: CGPoint(x: startX, y: startY))
                    for point in Self.curvePoints.dropFirst() {
                        let px = chartRect.minX + (CGFloat(point.soc - Self.minSoc) / CGFloat(Self.maxSoc - Self.minSoc)) * chartRect.width
                        let py = chartRect.maxY - (CGFloat(point.kw) / CGFloat(Self.maxPower)) * chartRect.height
                        p.addLine(to: CGPoint(x: px, y: py))
                    }
                }
                context.stroke(curvePath, with: .color(Color.appAccent), style: StrokeStyle(lineWidth: 2.5, lineCap: .round, lineJoin: .round))

                // --- Current SOC marker ---
                if let currentSoc = socPercent, currentSoc >= Self.minSoc {
                    let clampedSoc = min(max(currentSoc, Self.minSoc), Self.maxSoc)
                    // Interpolate power at the current SOC
                    let currentKw = interpolatePower(at: clampedSoc)
                    let dotX = chartRect.minX + (CGFloat(clampedSoc - Self.minSoc) / CGFloat(Self.maxSoc - Self.minSoc)) * chartRect.width
                    let dotY = chartRect.maxY - (CGFloat(currentKw) / CGFloat(Self.maxPower)) * chartRect.height

                    // Outer ring
                    let ringRect = CGRect(x: dotX - 6, y: dotY - 6, width: 12, height: 12)
                    context.fill(Path(ellipseIn: ringRect), with: .color(Color.appOnSurface))
                    // Inner dot
                    let dotRect = CGRect(x: dotX - 4, y: dotY - 4, width: 8, height: 8)
                    context.fill(Path(ellipseIn: dotRect), with: .color(Color.appAccent))
                }
            }
            .frame(height: 140)
            .accessibilityLabel("DC charge curve graph")
        }
        .cardStyle(.primary)
    }

    /// Linearly interpolate the charge curve to find power at any SOC between 10-80%.
    private func interpolatePower(at soc: Float) -> Float {
        let points = Self.curvePoints
        guard let first = points.first, let last = points.last else { return 0 }
        guard soc >= first.soc else { return first.kw }
        guard soc <= last.soc else { return last.kw }

        for i in 0 ..< points.count - 1 {
            let a = points[i]
            let b = points[i + 1]
            if soc >= a.soc && soc <= b.soc {
                let t = (soc - a.soc) / (b.soc - a.soc)
                return a.kw + t * (b.kw - a.kw)
            }
        }
        return last.kw
    }
}

// MARK: - Metric Tiles

struct MetricTilesGrid: View {
    let viewModel: DashboardViewModel

    private var telemetry: VehicleTelemetry { viewModel.telemetry }

    var body: some View {
        VStack(spacing: 12) {
            // Header
            HStack {
                Image(systemName: "chart.bar.fill")
                    .font(.ioniqCaption)
                Text("LIVE METRICS")
                    .font(.ioniqCaption.weight(.medium))
                    .ioniqStatLabel()
                Spacer()
            }
            .foregroundStyle(.secondary)

            AdaptiveMetricsGrid(minimumItemWidth: 175, spacing: 8, minColumns: 2, maxColumns: 4) {
                // Row 1
                MetricTile(
                    icon: "bolt.fill",
                    label: viewModel.isRegenerating ? "POWER · REGEN" : "POWER",
                    value: DashboardViewModel.format(telemetry.powerKw, unit: "kW", decimals: 1),
                    valueColor: viewModel.isRegenerating ? .appGreen : .appOnSurface,
                    detail: "Instantaneous HV pack power. Negative values draw energy while driving; positive values flow back in via regen or charging."
                )
                let cellIdxLabel: String = {
                    if let hi = telemetry.cellVoltMaxNo, let lo = telemetry.cellVoltMinNo {
                        return "CELL Δ · #\(hi)/#\(lo)"
                    }
                    return "CELL Δ"
                }()
                MetricTile(
                    icon: "chart.line.uptrend.xyaxis",
                    label: cellIdxLabel,
                    // cellVoltDelta is in volts; millivolts is the readable unit here.
                    value: telemetry.cellVoltDelta.map { String(format: "%.0f mV", $0 * 1000) } ?? "—",
                    valueColor: .cellDelta(telemetry.cellVoltDelta),
                    detail: "Spread between the highest and lowest cell voltages. Under 30 mV is healthy; 30–50 mV is elevated; above 50 mV warrants a battery check."
                )

                // Row 2
                MetricTile(
                    icon: "speedometer",
                    label: "SPEED",
                    value: viewModel.speed(telemetry.speedKph),
                    valueColor: .appAccent,
                    detail: "Vehicle speed reported by the car or GPS fallback when the ECU does not publish speed."
                )
                MetricTile(
                    icon: "battery.100percent",
                    label: "BMS SOC",
                    value: telemetry.socBms.map { String(format: "%.1f%%", $0) } ?? "—",
                    valueColor: .appOnSurface,
                    detail: "Raw pack state of charge from the BMS before the instrument cluster's top and bottom safety buffers are applied."
                )

                // Row 3
                MetricTile(
                    icon: "battery.100percent.bolt",
                    label: "HV VOLTAGE",
                    value: DashboardViewModel.format(telemetry.packVoltage, unit: "V", decimals: 0),
                    valueColor: .appAccent,
                    detail: "Total high-voltage traction pack voltage. Rises with state of charge and under charging; sags briefly under heavy acceleration."
                )
                MetricTile(
                    icon: "heart.text.clipboard",
                    label: "SOH",
                    value: telemetry.soh.map { String(format: "%.0f%%", $0) } ?? "—",
                    valueColor: .appGreen,
                    detail: "BMS-estimated battery State of Health relative to factory usable capacity."
                )

                // Row 4
                MetricTile(
                    icon: "battery.25percent",
                    label: "AUX BATTERY",
                    value: DashboardViewModel.format(telemetry.auxVoltage, unit: "V", decimals: 1),
                    // Below ~12.0 V the 12 V battery is draining faster than the DC-DC
                    // replaces it — the classic E-GMP no-start warning.
                    valueColor: (telemetry.auxVoltage ?? 12.6) < 12.0 ? .appAmber : .appGreen,
                    detail: "12 V auxiliary battery voltage. Healthy while awake is 12.4–14.8 V; below 12.0 V indicates the 12 V battery is draining faster than the DC-DC converter tops it up."
                )
                MetricTile(
                    icon: "thermometer.medium",
                    label: "PACK TEMP",
                    value: viewModel.temperature(viewModel.packTempC.map(Float.init)),
                    valueColor: .packTemp(viewModel.packTempC),
                    detail: "Average traction battery module temperature. Below 5 °C throttles DC fast charging; 5–40 °C is ideal; above 50 °C risks thermal derating."
                )
            }
        }
        .cardStyle(.primary)
    }
}

// MARK: - Tire Pressure

struct TirePressureVisualizerCard: View {
    let viewModel: DashboardViewModel
    @ScaledMetric(relativeTo: .headline) private var primaryFontSize: CGFloat = 18
    @ScaledMetric(relativeTo: .caption2) private var secondaryFontSize: CGFloat = 10
    @ScaledMetric(relativeTo: .caption2) private var tempFontSize: CGFloat = 11

    /// Below this an E-GMP tire is meaningfully under-inflated.
    private static let lowPressureKpa: Float = 220

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Image(systemName: "tire")
                    .font(.ioniqCaption)
                Text("TIRE PRESSURE")
                    .font(.ioniqCaption.weight(.medium))
                    .ioniqStatLabel()
                Spacer()
            }
            .foregroundStyle(.secondary)

            let pressures = viewModel.telemetry.tirePressuresKpa
            let temps = viewModel.telemetry.tireTempsC

            HStack(spacing: 12) {
                VStack(spacing: 12) {
                    tireSquare("FL", pressures?.fl, temps?.fl)
                    tireSquare("RL", pressures?.rl, temps?.rl)
                }

                Spacer(minLength: 4)
                topDownCarSilhouette
                Spacer(minLength: 4)

                VStack(spacing: 12) {
                    tireSquare("FR", pressures?.fr, temps?.fr)
                    tireSquare("RR", pressures?.rr, temps?.rr)
                }
            }
        }
        .cardStyle(.primary)
    }

    /// Centered top-down car silhouette spanning both front and rear tire rows
    /// so each corner maps spatially to its wheel at a glance.
    private var topDownCarSilhouette: some View {
        VStack(spacing: 4) {
            Image(systemName: "chevron.up")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.appSurfaceVariant)
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(Color.appOutline, lineWidth: 1.5)
                    )
                VStack(spacing: 10) {
                    // Windshield
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.appAccent.opacity(0.22))
                        .frame(width: 42, height: 18)
                    // Roof cabin
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.appSurface.opacity(0.7))
                        .frame(width: 38, height: 36)
                    // Rear glass
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(Color.appAccent.opacity(0.14))
                        .frame(width: 38, height: 12)
                }
            }
            .frame(width: 62, height: 124)
        }
        .accessibilityHidden(true)
    }

    private func tireSquare(_ label: String, _ kpa: Float?, _ tempC: Float?) -> some View {
        let isLow = (kpa ?? .greatestFiniteMagnitude) < Self.lowPressureKpa
        let isWarning = (kpa ?? .greatestFiniteMagnitude) < (Self.lowPressureKpa + 15)
        let roundedPsi = kpa.map { Int(($0 * 0.145038).rounded()) }
        let roundedKpa = kpa.map { Int($0.rounded()) }
        let isImperial = viewModel.unitSystem == .imperial

        let primaryText: String = {
            if isImperial {
                return roundedPsi.map { "\($0) PSI" } ?? "—"
            }
            return roundedKpa.map { "\($0) kPa" } ?? "—"
        }()
        let secondaryText: String = {
            if isImperial {
                return roundedKpa.map { "\($0) kPa" } ?? "—"
            }
            return roundedPsi.map { "\($0) PSI" } ?? "—"
        }()
        let accessibilityText: String = {
            guard let psi = roundedPsi, let kpaVal = roundedKpa else { return "No data" }
            let reading = isImperial ? "\(psi) PSI, \(kpaVal) kPa" : "\(kpaVal) kPa, \(psi) PSI"
            return reading + (isLow ? ", low" : "")
        }()

        let statusColor: Color = {
            if kpa == nil { return .secondary }
            if isLow { return Color.appRed }
            if isWarning { return Color.appAmber }
            return Color.appGreen
        }()

        return VStack(spacing: 2) {
            HStack(spacing: 3) {
                Text(label)
                    .font(.ioniqCaption.weight(.bold))
                Circle()
                    .fill(statusColor)
                    .frame(width: 6, height: 6)
            }
            Text(primaryText)
                .font(.system(size: primaryFontSize, weight: .bold))
                .monospacedDigit()
                .contentTransition(.numericText())
                .animation(.snappy(duration: 0.25), value: primaryText)
                .foregroundStyle(isLow ? Color.appRed : Color.appOnSurface)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(secondaryText)
                .font(.system(size: secondaryFontSize))
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Text(viewModel.temperature(tempC))
                .font(.system(size: tempFontSize))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 82)
        .padding(8)
        .background(statusColor.opacity(0.10))
        .overlay(
            RoundedRectangle(cornerRadius: .cornerSmall)
                .stroke(statusColor.opacity(0.3), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: .cornerSmall))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(label) tire")
        .accessibilityValue(accessibilityText)
    }
}

#Preview("iPhone Duo Inner (626×890)") {
    DashboardView(selectedTab: .constant(.dashboard))
        .environment(AppServices.shared)
        .frame(width: 626, height: 890)
        .environment(\.horizontalSizeClass, .regular)
        .environment(\.verticalSizeClass, .regular)
}

#Preview("iPhone Duo Tent / Landscape (890×626)") {
    DashboardView(selectedTab: .constant(.dashboard))
        .environment(AppServices.shared)
        .frame(width: 890, height: 626)
        .environment(\.horizontalSizeClass, .regular)
        .environment(\.verticalSizeClass, .regular)
}

#Preview("iPhone Duo Outer (466×678)") {
    DashboardView(selectedTab: .constant(.dashboard))
        .environment(AppServices.shared)
        .frame(width: 466, height: 678)
        .environment(\.horizontalSizeClass, .compact)
        .environment(\.verticalSizeClass, .regular)
}
