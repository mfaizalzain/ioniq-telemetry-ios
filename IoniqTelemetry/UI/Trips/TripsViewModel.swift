import Combine
import CorePersistence
import CoreDomain
import Foundation

/// Trip history backed by `TripLogRepository`.
///
/// Reads through the repository rather than `@Query` so pending in-memory samples
/// are flushed first — a trip that just ended is otherwise missing its tail.
@Observable
@MainActor
final class TripsViewModel {

    enum TripFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case longDrives = "Long drives"
        case withNotes = "With notes"

        var id: String { rawValue }
    }

    enum ChargeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case dc = "DC fast"
        case ac = "AC"

        var id: String { rawValue }
    }

    struct MonthGroup: Identifiable {
        let id: String
        let title: String
        let trips: [TripEntity]
    }

    private(set) var trips: [TripEntity] = []
    private(set) var chargeSessions: [ChargeSessionEntity] = []
    private(set) var summary: TripSummary?
    private(set) var errorMessage: String?
    private(set) var unitSystem: UnitSystem = .metric
    private(set) var isPro = false
    private(set) var aiKey: String?
    private(set) var aiProvider = AiProvider.gemini
    private(set) var aiFeaturesEnabled = true
    var searchText: String = ""
    var tripFilter: TripFilter = .all
    var chargeFilter: ChargeFilter = .all

    /// Vehicle baseline efficiency in kWh/100km. Derived from recent trips when data
    /// is available, or nil before enough data exists.
    var efficiencyBaseline: Double? {
        let values = trips.compactMap { trip -> Double? in
            guard trip.endTime != nil,
                  let consumption = trip.avgConsumptionKwhPer100km,
                  consumption > 0 else { return nil }
            return Double(consumption)
        }
        guard values.count >= 3 else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    /// Set after a delete so the UI can offer an undo before the row is gone for good.
    private(set) var recentlyDeleted: TripEntity?
    /// Unique token incremented on every delete so consecutive deletes reset the UndoBar timer.
    private(set) var undoToken = UUID()

    private static let monthKeyFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM"
        return formatter
    }()

    private static let monthTitleFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMM yyyy")
        return formatter
    }()

    private let services: AppServices
    private var cancellables = Set<AnyCancellable>()

    init(services: AppServices) {
        self.services = services
        let initialPrefs = services.preferences.currentPreferences
        self.unitSystem = initialPrefs.unitSystem
        self.aiKey = initialPrefs.aiKey
        self.aiProvider = initialPrefs.aiProvider
        self.aiFeaturesEnabled = initialPrefs.aiFeaturesEnabled
        self.isPro = services.isPro

        services.preferences.preferences
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                self?.unitSystem = $0.unitSystem
                self?.aiKey = $0.aiKey
                self?.aiProvider = $0.aiProvider
                self?.aiFeaturesEnabled = $0.aiFeaturesEnabled
            }
            .store(in: &cancellables)

        services.entitlement.isPro
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.isPro = $0 }
            .store(in: &cancellables)
    }

    // MARK: - Loading

    func refresh() {
        do {
            trips = try services.tripLog.trips()
            chargeSessions = try services.tripLog.chargeSessions()
            summary = try services.tripLog.getTripSummary(from: .distantPast, to: .distantFuture)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    var filteredTrips: [TripEntity] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trips.filter { trip in
            switch tripFilter {
            case .all:
                break
            case .longDrives:
                guard trip.distanceKm >= 50 else { return false }
            case .withNotes:
                guard let note = trip.note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return false
                }
            }
            guard !needle.isEmpty else { return true }
            if let note = trip.note, note.localizedCaseInsensitiveContains(needle) {
                return true
            }
            let dateText = trip.startTime.formatted(date: .abbreviated, time: .shortened)
            return dateText.localizedCaseInsensitiveContains(needle)
        }
    }

    var monthGroups: [MonthGroup] {
        Dictionary(grouping: filteredTrips) { Self.monthKeyFormatter.string(from: $0.startTime) }
            .sorted { $0.key > $1.key }
            .compactMap { key, value in
                guard let first = value.first else { return nil }
                return MonthGroup(
                    id: key,
                    title: Self.monthTitleFormatter.string(from: first.startTime),
                    trips: value.sorted { $0.startTime > $1.startTime }
                )
            }
    }

    var filteredChargeSessions: [ChargeSessionEntity] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return chargeSessions.filter { session in
            let isDC = session.chargeType.localizedCaseInsensitiveContains("DC")
            switch chargeFilter {
            case .all: break
            case .dc: guard isDC else { return false }
            case .ac: guard !isDC else { return false }
            }
            guard !needle.isEmpty else { return true }
            if session.chargeType.localizedCaseInsensitiveContains(needle) {
                return true
            }
            let dateText = session.startTime.formatted(date: .abbreviated, time: .shortened)
            return dateText.localizedCaseInsensitiveContains(needle)
        }
    }

    func temperature(_ celsius: Float?) -> String {
        guard let celsius else { return "—" }
        return unitSystem == .imperial
            ? String(format: "%.0f°F", celsius * 9 / 5 + 32)
            : String(format: "%.0f°C", celsius)
    }

    // MARK: - Mutations

    func delete(_ trip: TripEntity) {
        do {
            try services.tripLog.deleteTrip(id: trip.id)
            recentlyDeleted = trip
            undoToken = UUID()
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// No undo here, unlike trips: a charge session has no restore path in the
    /// repository, so the UI confirms before calling this.
    func deleteChargeSession(_ session: ChargeSessionEntity) {
        do {
            try services.tripLog.deleteChargeSession(id: session.id)
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func undoDelete() {
        guard let trip = recentlyDeleted else { return }
        do {
            try services.tripLog.restoreTrip(trip)
            recentlyDeleted = nil
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func dismissUndo() { recentlyDeleted = nil }
    func dismissError() { errorMessage = nil }

    func setNote(_ note: String?, for trip: TripEntity) {
        do {
            try services.tripLog.setTripNote(id: trip.id, note: note)
            refresh()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func samples(for trip: TripEntity) -> [SampleEntity] {
        (try? services.tripLog.samplesForTrip(tripId: trip.id)) ?? []
    }

    // MARK: - Formatting

    func distance(_ km: Float) -> String {
        unitSystem == .imperial
            ? String(format: "%.1f mi", km * 0.621371)
            : String(format: "%.1f km", km)
    }

    var distanceUnit: String { unitSystem == .imperial ? "mi" : "km" }

    /// Consumption is conventionally shown per 100 km (metric) or as mi/kWh
    /// (imperial), which is a reciprocal — not just a scaled value.
    func efficiency(_ kwhPer100km: Float?) -> String {
        guard let kwhPer100km, kwhPer100km > 0 else { return "—" }
        if unitSystem == .imperial {
            let milesPerKwh = 62.1371 / kwhPer100km
            return String(format: "%.1f mi/kWh", milesPerKwh)
        }
        return String(format: "%.1f kWh/100km", kwhPer100km)
    }

    func duration(_ trip: TripEntity) -> String {
        guard let end = trip.endTime else { return "In progress" }
        return formatMinutes(Int(end.timeIntervalSince(trip.startTime) / 60))
    }

    func duration(_ session: ChargeSessionEntity) -> String {
        guard let end = session.endTime else { return "Charging…" }
        return formatMinutes(Int(end.timeIntervalSince(session.startTime) / 60))
    }

    private func formatMinutes(_ minutes: Int) -> String {
        minutes >= 60
            ? "\(minutes / 60)h \(minutes % 60)m"
            : "\(minutes)m"
    }
}
