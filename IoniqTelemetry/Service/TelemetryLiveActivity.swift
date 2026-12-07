import ActivityKit
import os
import Foundation
private let log = Logger(subsystem: "com.fmz.ioniqtelemetry", category: "liveactivity")


/// Live Activity content: SOC, range, charging state — glanceable on the lock
/// screen / Dynamic Island while a drive or charge is in progress (feature
/// suggestion #2). Started when the adapter connects, updated on meaningful
/// changes, ended on disconnect.
struct TelemetryActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        var socPercent: Double
        var rangeKm: Double
        var isCharging: Bool
    }
    var vehicleName: String
}

@MainActor
enum TelemetryLiveActivity {
    private static var activeId: String?

    private nonisolated static func updateActivity(id: String, content: ActivityContent<TelemetryActivityAttributes.ContentState>) async {
        guard let target = Activity<TelemetryActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        await target.update(content)
    }

    private nonisolated static func endActivities(ids: Set<String>) async {
        for activity in Activity<TelemetryActivityAttributes>.activities where ids.contains(activity.id) {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    static func start(vehicleName: String, soc: Double, rangeKm: Double, isCharging: Bool) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let state = TelemetryActivityAttributes.ContentState(
            socPercent: soc, rangeKm: rangeKm, isCharging: isCharging
        )
        let content = ActivityContent(state: state, staleDate: nil)

        // Drop a cached handle if the user already dismissed it from the lock screen.
        let existing = Activity<TelemetryActivityAttributes>.activities
        if let id = activeId, existing.first(where: { $0.id == id && $0.activityState == .active }) == nil {
            activeId = nil
        }

        // Reconcile any orphaned Live Activities left behind by a previous process.
        if activeId == nil, let adopted = existing.first(where: { $0.activityState == .active }) {
            let adoptedId = adopted.id
            let extraIds = Set(existing.map(\.id).filter { $0 != adoptedId })
            activeId = adoptedId
            Task {
                await updateActivity(id: adoptedId, content: content)
                if !extraIds.isEmpty {
                    await endActivities(ids: extraIds)
                }
            }
            return
        }

        guard activeId == nil else {
            update(soc: soc, rangeKm: rangeKm, isCharging: isCharging)
            return
        }

        let orphanIds = Set(existing.map(\.id))
        if !orphanIds.isEmpty {
            Task {
                await endActivities(ids: orphanIds)
            }
        }

        let attributes = TelemetryActivityAttributes(vehicleName: vehicleName)
        do {
            let created = try Activity.request(attributes: attributes, content: content, pushType: nil)
            activeId = created.id
        } catch {
            log.error("[LiveActivity] start failed: \(error.localizedDescription)")
        }
    }

    static func update(soc: Double, rangeKm: Double, isCharging: Bool) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let id = activeId else { return }
        let existing = Activity<TelemetryActivityAttributes>.activities
        guard existing.first(where: { $0.id == id && $0.activityState == .active }) != nil else {
            activeId = nil
            return
        }
        let state = TelemetryActivityAttributes.ContentState(
            socPercent: soc, rangeKm: rangeKm, isCharging: isCharging
        )
        let content = ActivityContent(state: state, staleDate: nil)
        Task {
            await updateActivity(id: id, content: content)
        }
    }

    static func stop() {
        var ids = Set(Activity<TelemetryActivityAttributes>.activities.map(\.id))
        if let id = activeId {
            ids.insert(id)
        }
        activeId = nil
        guard !ids.isEmpty else { return }
        Task {
            await endActivities(ids: ids)
        }
    }
}
