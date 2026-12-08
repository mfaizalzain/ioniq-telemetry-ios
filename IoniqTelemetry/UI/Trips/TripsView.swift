import CorePersistence
import CoreDomain
import CoreUI
import SwiftUI

struct TripsView: View {
    private enum HistoryTab: Hashable { case trips, charging }

    /// Single delete target so the two confirmation dialogs share one `.alert`.
    /// SwiftUI only honors the last `.alert` attached to a view — the two chained
    /// alerts used to leave the trip-delete one silently dead while the
    /// charge-session one worked.
    private enum DeleteTarget: Identifiable {
        case trip(TripEntity)
        case session(ChargeSessionEntity)

        var id: String {
            switch self {
            case .trip(let t): t.id
            case .session(let s): s.id
            }
        }
    }

    @Environment(AppServices.self) private var services
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var viewModel: TripsViewModel?
    @State private var pendingDelete: DeleteTarget?
    @State private var tab: HistoryTab = .trips
    @State private var selectedTripId: String?
    @State private var selectedSessionId: String?
    @State private var deleteFeedbackCount = 0
    @State private var undoFeedbackCount = 0

    var body: some View {
        Group {
            if horizontalSizeClass == .regular {
                // iPhone Duo inner display: two-pane split view adapts naturally
                // across the centre fold with the drive list on the leading side
                // and TripDetailView on the trailing side.
                NavigationSplitView {
                    sidebarBody
                        .navigationTitle("Trips")
                } detail: {
                    if let viewModel, tab == .trips {
                        if let trip = selectedTrip(in: viewModel) {
                            TripDetailView(trip: trip, viewModel: viewModel)
                                .id(trip.id)
                        } else {
                            ContentUnavailableView(
                                "Select a Trip",
                                systemImage: "road.lanes",
                                description: Text("Choose a drive from the list to view its route, telemetry charts, and AI briefing.")
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.appBackground)
                        }
                    } else if let viewModel {
                        if let session = selectedSession(in: viewModel) {
                            ChargeSessionDetailView(session: session, viewModel: viewModel)
                                .id(session.id)
                        } else {
                            ContentUnavailableView(
                                "Select a Charge Session",
                                systemImage: "bolt.car.fill",
                                description: Text("Choose a charging session from the list to view energy added, power curve summary, and thermal stats.")
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.appBackground)
                        }
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background(Color.appBackground)
                    }
                }
            } else {
                NavigationStack {
                    sidebarBody
                        // Kept in step with the bottom tab bar's label, which still says Trips.
                        .navigationTitle("Trips")
                }
            }
        }
        .overlay(alignment: .bottom) {
            if let viewModel, viewModel.recentlyDeleted != nil {
                UndoBar(
                    token: viewModel.undoToken,
                    message: "Trip deleted",
                    onUndo: {
                        undoFeedbackCount += 1
                        viewModel.undoDelete()
                    },
                    onDismiss: { viewModel.dismissUndo() }
                )
                .padding(.horizontal)
                .padding(.bottom, 8)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: viewModel?.undoToken)
        .alert(item: $pendingDelete) { target in
            switch target {
            case .trip:
                Alert(
                    title: Text("Delete this trip?"),
                    message: Text("You can undo this right after."),
                    primaryButton: .destructive(Text("Delete")) {
                        if case .trip(let trip) = target {
                            if selectedTripId == trip.id { selectedTripId = nil }
                            deleteFeedbackCount += 1
                            viewModel?.delete(trip)
                        }
                    },
                    secondaryButton: .cancel()
                )
            case .session:
                Alert(
                    title: Text("Delete this charge session?"),
                    message: Text("This can't be undone."),
                    primaryButton: .destructive(Text("Delete")) {
                        if case .session(let session) = target {
                            if selectedSessionId == session.id { selectedSessionId = nil }
                            deleteFeedbackCount += 1
                            viewModel?.deleteChargeSession(session)
                        }
                    },
                    secondaryButton: .cancel()
                )
            }
        }
        .sensoryFeedback(.warning, trigger: deleteFeedbackCount)
        .sensoryFeedback(.success, trigger: undoFeedbackCount)
        .task {
            if viewModel == nil { viewModel = TripsViewModel(services: services) }
            viewModel?.refresh()
            if selectedTripId == nil {
                selectedTripId = viewModel?.trips.first?.id
            }
            if selectedSessionId == nil {
                selectedSessionId = viewModel?.chargeSessions.first?.id
            }
        }
    }

    private func selectedTrip(in viewModel: TripsViewModel) -> TripEntity? {
        if let id = selectedTripId, let match = viewModel.filteredTrips.first(where: { $0.id == id }) {
            return match
        }
        return viewModel.filteredTrips.first
    }

    private func selectedSession(in viewModel: TripsViewModel) -> ChargeSessionEntity? {
        if let id = selectedSessionId, let match = viewModel.filteredChargeSessions.first(where: { $0.id == id }) {
            return match
        }
        return viewModel.filteredChargeSessions.first
    }

    @ViewBuilder
    private var sidebarBody: some View {
        Group {
            if let viewModel {
                VStack(spacing: 0) {
                    Picker("History", selection: $tab) {
                        Text("Drives (\(viewModel.trips.count))").tag(HistoryTab.trips)
                        Text("Charging (\(viewModel.chargeSessions.count))").tag(HistoryTab.charging)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.bottom, 8)

                    filterChips(viewModel)

                    if let errorMessage = viewModel.errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(Color.appRed)
                            Text(errorMessage)
                                .font(.caption)
                                .foregroundStyle(Color.appRed)
                            Spacer()
                            Button {
                                viewModel.dismissError()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss error")
                        }
                        .padding(10)
                        .background(Color.appRed.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal)
                        .padding(.bottom, 8)
                    }

                    switch tab {
                    case .trips:
                        if viewModel.trips.isEmpty {
                            EmptyTripsView()
                        } else if viewModel.filteredTrips.isEmpty {
                            ContentUnavailableView.search(text: viewModel.searchText)
                        } else {
                            tripList(viewModel)
                        }
                    case .charging:
                        if viewModel.chargeSessions.isEmpty {
                            EmptyChargeHistoryView()
                        } else if viewModel.filteredChargeSessions.isEmpty {
                            ContentUnavailableView.search(text: viewModel.searchText)
                        } else {
                            chargeList(viewModel)
                        }
                    }
                }
            } else {
                ProgressView()
            }
        }
        .background(Color.appBackground)
        .searchable(
            text: Binding(
                get: { viewModel?.searchText ?? "" },
                set: { viewModel?.searchText = $0 }
            ),
            prompt: tab == .trips ? "Search notes or dates" : "Search charging sessions"
        )
    }

    @ViewBuilder
    private func filterChips(_ viewModel: TripsViewModel) -> some View {
        let hasItems = tab == .trips ? !viewModel.trips.isEmpty : !viewModel.chargeSessions.isEmpty
        if hasItems {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if tab == .trips {
                        ForEach(TripsViewModel.TripFilter.allCases) { filter in
                            let selected = viewModel.tripFilter == filter
                            Button {
                                withAnimation(.snappy(duration: 0.2)) {
                                    viewModel.tripFilter = filter
                                }
                            } label: {
                                Text(filter.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(selected ? Color.appAccent : Color.appSurface, in: Capsule())
                                    .foregroundStyle(selected ? Color.appOnAccent : Color.appOnSurface)
                            }
                            .buttonStyle(.plain)
                        }
                    } else {
                        ForEach(TripsViewModel.ChargeFilter.allCases) { filter in
                            let selected = viewModel.chargeFilter == filter
                            Button {
                                withAnimation(.snappy(duration: 0.2)) {
                                    viewModel.chargeFilter = filter
                                }
                            } label: {
                                Text(filter.rawValue)
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(selected ? Color.appAccent : Color.appSurface, in: Capsule())
                                    .foregroundStyle(selected ? Color.appOnAccent : Color.appOnSurface)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
        }
    }

    private func tripList(_ viewModel: TripsViewModel) -> some View {
        List {
            if let summary = viewModel.summary, summary.totalTrips > 0 {
                Section {
                    TripSummaryHeader(summary: summary, viewModel: viewModel)
                }
                .listRowBackground(Color.appSurface)
            }

            ForEach(viewModel.monthGroups) { group in
                Section(group.title) {
                    ForEach(group.trips, id: \.id) { trip in
                        Group {
                            if horizontalSizeClass == .regular {
                                Button {
                                    selectedTripId = trip.id
                                } label: {
                                    TripCard(trip: trip, viewModel: viewModel)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .listRowBackground(
                                    selectedTrip(in: viewModel)?.id == trip.id
                                        ? Color.appAccent.opacity(0.14)
                                        : Color.appSurface
                                )
                            } else {
                                NavigationLink {
                                    TripDetailView(trip: trip, viewModel: viewModel)
                                } label: {
                                    TripCard(trip: trip, viewModel: viewModel)
                                }
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                pendingDelete = .trip(trip)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                        }
                    }
                }
                .listRowBackground(Color.appSurface)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .refreshable { viewModel.refresh() }
    }

    private func chargeList(_ viewModel: TripsViewModel) -> some View {
        List {
            ForEach(viewModel.filteredChargeSessions, id: \.id) { session in
                Group {
                    if horizontalSizeClass == .regular {
                        Button {
                            selectedSessionId = session.id
                        } label: {
                            ChargeSessionCard(session: session, viewModel: viewModel)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(
                            selectedSession(in: viewModel)?.id == session.id
                                ? Color.appAccent.opacity(0.14)
                                : Color.appSurface
                        )
                    } else {
                        NavigationLink {
                            ChargeSessionDetailView(session: session, viewModel: viewModel)
                        } label: {
                            ChargeSessionCard(session: session, viewModel: viewModel)
                        }
                        .listRowBackground(Color.appSurface)
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        pendingDelete = .session(session)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .refreshable { viewModel.refresh() }
    }
}

// MARK: - Summary

struct TripSummaryHeader: View {
    let summary: TripSummary
    let viewModel: TripsViewModel

    var body: some View {
        HStack(spacing: 0) {
            stat("TRIPS", "\(summary.totalTrips)")
            Divider().frame(height: 32)
            stat("DISTANCE", viewModel.distance(summary.totalDistanceKm))
            Divider().frame(height: 32)
            stat("AVG", viewModel.efficiency(summary.avgEfficiencyKwhPer100km))
        }
        .padding(.vertical, 6)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(spacing: 4) {
            Text(label)
                .font(.ioniqCaption)
                .foregroundStyle(.secondary)
                .ioniqStatLabel()
            Text(value)
                .font(.system(size: 15, weight: .semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Trip Card

struct TripCard: View {
    let trip: TripEntity
    let viewModel: TripsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "car.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.appAccent)
                    .frame(width: 36, height: 36)
                    .background(Color.appAccent.opacity(0.15))
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(trip.startTime, format: .dateTime.weekday(.abbreviated).day().month().hour().minute())
                        .font(.subheadline.weight(.medium))
                    Text(viewModel.duration(trip))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 0) {
                stat("DISTANCE", viewModel.distance(trip.distanceKm))
                stat("ENERGY", String(format: "%.1f kWh", trip.energyUsedKwh))
                stat("EFFICIENCY", viewModel.efficiency(trip.avgConsumptionKwhPer100km))
            }

            SocBar(startSoc: trip.startSoc, endSoc: trip.endSoc)

            if let note = trip.note, !note.isEmpty {
                Label {
                    Text(truncatedNote(note))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } icon: {
                    Image(systemName: "note.text")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(.vertical, 6)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.ioniqCaption)
                .foregroundStyle(.secondary)
                .ioniqStatLabel()
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    /// Trim note to ~50 characters with ellipsis if longer.
    private func truncatedNote(_ note: String) -> String {
        let maxLen = 50
        guard note.count > maxLen else { return note }
        let end = note.index(note.startIndex, offsetBy: maxLen)
        return String(note[..<end]).trimmingCharacters(in: .whitespaces) + "…"
    }
}

// MARK: - Charge Session Card

/// One logged charge session. Sessions are captured automatically by
/// `TripLogRepository` whenever the car draws power while stationary.
struct ChargeSessionCard: View {
    let session: ChargeSessionEntity
    let viewModel: TripsViewModel

    private var isDC: Bool { session.chargeType.localizedCaseInsensitiveContains("DC") }

    private var socGain: Int? {
        guard let end = session.endSoc, end >= session.startSoc else { return nil }
        return Int(end - session.startSoc)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: isDC ? "bolt.fill" : "powerplug.fill")
                    .font(.system(size: 15))
                    .foregroundStyle(Color.appGreen)
                    .frame(width: 36, height: 36)
                    .background(Color.appGreen.opacity(0.15))
                    .clipShape(Circle())

                VStack(alignment: .leading, spacing: 2) {
                    Text(session.startTime, format: .dateTime.weekday(.abbreviated).day().month().hour().minute())
                        .font(.subheadline.weight(.medium))
                    Text(isDC ? "DC fast charge" : "AC charge")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Divider()

            HStack(spacing: 0) {
                stat("ADDED", String(format: "+%.1f kWh", session.energyAddedKwh))
                stat("PEAK", String(format: "%.1f kW", session.peakPowerKw))
                stat("AVERAGE", String(format: "%.1f kW", session.avgPowerKw))
                stat("DURATION", viewModel.duration(session))
            }

            SocBar(startSoc: session.startSoc, endSoc: session.endSoc)

            if let socGain {
                Text("+\(socGain)% state of charge")
                    .font(.caption)
                    .foregroundStyle(Color.appGreen)
            }
        }
        .padding(.vertical, 6)
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.ioniqCaption)
                .foregroundStyle(.secondary)
                .ioniqStatLabel()
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .monospacedDigit()
                .minimumScaleFactor(0.7)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// Start → end state of charge as a single bar, so the drain is readable at a glance.
struct SocBar: View {
    let startSoc: Float
    let endSoc: Float?

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.appOutline)
                    Capsule()
                        .fill(Color.appAccent)
                        .frame(width: geometry.size.width * CGFloat(min(max(startSoc, 0), 100) / 100))
                    if let endSoc {
                        Capsule()
                            .fill(Color.appAccent.opacity(0.35))
                            .frame(width: geometry.size.width * CGFloat(min(max(endSoc, 0), 100) / 100))
                    }
                }
            }
            .frame(height: 6)

            HStack {
                Text(String(format: "%.0f%%", startSoc))
                Spacer()
                Text(endSoc.map { String(format: "%.0f%%", $0) } ?? "—")
            }
            .font(.ioniqCaption)
            .monospacedDigit()
            .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("State of charge")
        .accessibilityValue(
            "From \(Int(startSoc)) percent to \(endSoc.map { "\(Int($0)) percent" } ?? "unknown")"
        )
    }
}

// MARK: - Charge Session Detail

/// Detail view for one logged charge session — shown in the NavigationSplitView
/// trailing pane on regular-width displays and pushed via NavigationLink on iPhone.
struct ChargeSessionDetailView: View {
    let session: ChargeSessionEntity
    let viewModel: TripsViewModel

    private var isDC: Bool { session.chargeType.localizedCaseInsensitiveContains("DC") }

    private var socGain: Int? {
        guard let end = session.endSoc, end >= session.startSoc else { return nil }
        return Int((end - session.startSoc).rounded())
    }

    private var curveSustainabilityPercent: Int? {
        guard session.peakPowerKw > 0, session.avgPowerKw > 0 else { return nil }
        return min(100, Int(((session.avgPowerKw / session.peakPowerKw) * 100).rounded()))
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerCard
                metricsCard
                socCard
                if session.packTempStartC != nil || curveSustainabilityPercent != nil {
                    insightsCard
                }
            }
            .padding(.vertical)
        }
        .background(Color.appBackground)
        .navigationTitle(isDC ? "DC Fast Charge" : "AC Charge")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            Image(systemName: isDC ? "bolt.fill" : "powerplug.fill")
                .font(.title2)
                .foregroundStyle(Color.appGreen)
                .frame(width: 48, height: 48)
                .background(Color.appGreen.opacity(0.15), in: Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(session.startTime, format: .dateTime.weekday(.wide).month().day().hour().minute())
                    .font(.headline)
                if let end = session.endTime {
                    Text("Ended \(end.formatted(date: .omitted, time: .shortened)) · \(viewModel.duration(session))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Session in progress")
                        .font(.subheadline)
                        .foregroundStyle(Color.appGreen)
                }
            }
            Spacer()
        }
        .cardStyle(.primary)
    }

    private var metricsCard: some View {
        AdaptiveMetricsGrid(minimumItemWidth: 150, spacing: 8, minColumns: 2, maxColumns: 4) {
            MetricTile(
                icon: "battery.100percent.bolt",
                label: "ENERGY ADDED",
                value: String(format: "+%.1f kWh", session.energyAddedKwh),
                valueColor: .appGreen
            )
            MetricTile(
                icon: "bolt.fill",
                label: "PEAK POWER",
                value: String(format: "%.1f kW", session.peakPowerKw),
                valueColor: .appAccent
            )
            MetricTile(
                icon: "gauge.with.dots.needle.50percent",
                label: "AVG POWER",
                value: String(format: "%.1f kW", session.avgPowerKw)
            )
            MetricTile(
                icon: "clock.fill",
                label: "DURATION",
                value: viewModel.duration(session)
            )
        }
        .cardStyle(.primary)
    }

    private var socCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("STATE OF CHARGE")
                    .font(.ioniqCaption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .ioniqStatLabel()
                Spacer()
                if let socGain {
                    Text("+\(socGain)%")
                        .font(.subheadline.weight(.bold))
                        .monospacedDigit()
                        .foregroundStyle(Color.appGreen)
                }
            }
            SocBar(startSoc: session.startSoc, endSoc: session.endSoc)
        }
        .cardStyle(.primary)
    }

    private var insightsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SESSION CONDITIONS")
                .font(.ioniqCaption.weight(.medium))
                .foregroundStyle(.secondary)
                .ioniqStatLabel()

            if let startTemp = session.packTempStartC {
                LabeledContent("Pack temperature at start") {
                    Text(viewModel.temperature(startTemp))
                        .monospacedDigit()
                        .foregroundStyle(Color.packTemp(Int(startTemp.rounded())))
                }
                .font(.subheadline)
            }

            if let sustainability = curveSustainabilityPercent {
                LabeledContent("Average / peak power ratio") {
                    Text("\(sustainability)%")
                        .monospacedDigit()
                        .foregroundStyle(Color.appOnSurface)
                }
                .font(.subheadline)
            }
        }
        .cardStyle(.primary)
    }
}

// MARK: - Undo

struct UndoBar: View {
    let token: UUID
    let message: String
    let onUndo: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack {
            Text(message)
                .font(.subheadline)
            Spacer()
            Button("Undo", action: onUndo)
                .font(.subheadline.weight(.semibold))
                .tint(Color.appAccent)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(Color.appSurfaceVariant, in: RoundedRectangle(cornerRadius: 12))
        // Keyed on a unique delete token so consecutive deletes with the same
        // message always restart the 5-second countdown.
        .task(id: token) {
            // Matches the system snackbar dwell time before the undo lapses.
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            onDismiss()
        }
    }
}

// MARK: - Empty State

struct EmptyTripsView: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "car.front.waves.down")
                .font(.system(size: 56))
                .foregroundStyle(.tertiary)
            Text("No Recorded Trips Yet")
                .font(.title2.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Trips are logged automatically whenever the vehicle ignition is active. Start driving and they'll appear here.")
                .font(.body)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Spacer()
        }
    }
}

struct EmptyChargeHistoryView: View {
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "bolt.badge.clock")
                .font(.system(size: 56))
                .foregroundStyle(.tertiary)
            Text("No Charge History Yet")
                .font(.title2.weight(.medium))
                .foregroundStyle(.secondary)
            Text("Charging sessions are logged automatically whenever the adapter is connected and the car is charging.")
                .font(.body)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 40)
            Spacer()
        }
    }
}
