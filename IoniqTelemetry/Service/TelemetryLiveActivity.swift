import ActivityKit
import os
import Foundation
private let log = Logger(subsystem: "com.fmz.ioniqtelemetry", category: "liveactivity")


/// Live Activity lifecycle: SOC, range, charging state, and power — glanceable
/// on the Lock Screen and Dynamic Island while a drive or charge is in progress.
/// Started when the adapter connects, updated on meaningful changes, ended on
/// disconnect. `TelemetryActivityAttributes` lives in the shared
/// `IoniqTelemetryWidgets/TelemetryActivityAttributes.swift` file.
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

    static func start(
        vehicleName: String,
        soc: Double,
        rangeKm: Double,
        isCharging: Bool,
        powerKw: Double? = nil,
        chargeEtaMinutes: Int? = nil,
        chargeTargetSoc: Int? = nil,
        useImperial: Bool = false
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }

        let state = TelemetryActivityAttributes.ContentState(
            socPercent: soc,
            rangeKm: rangeKm,
            isCharging: isCharging,
            powerKw: powerKw,
            chargeEtaMinutes: chargeEtaMinutes,
            chargeTargetSoc: chargeTargetSoc,
            useImperial: useImperial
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
            update(
                soc: soc,
                rangeKm: rangeKm,
                isCharging: isCharging,
                powerKw: powerKw,
                chargeEtaMinutes: chargeEtaMinutes,
                chargeTargetSoc: chargeTargetSoc,
                useImperial: useImperial
            )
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

    static func update(
        soc: Double,
        rangeKm: Double,
        isCharging: Bool,
        powerKw: Double? = nil,
        chargeEtaMinutes: Int? = nil,
        chargeTargetSoc: Int? = nil,
        useImperial: Bool = false
    ) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        guard let id = activeId else { return }
        let existing = Activity<TelemetryActivityAttributes>.activities
        guard existing.first(where: { $0.id == id && $0.activityState == .active }) != nil else {
            activeId = nil
            return
        }
        let state = TelemetryActivityAttributes.ContentState(
            socPercent: soc,
            rangeKm: rangeKm,
            isCharging: isCharging,
            powerKw: powerKw,
            chargeEtaMinutes: chargeEtaMinutes,
            chargeTargetSoc: chargeTargetSoc,
            useImperial: useImperial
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
