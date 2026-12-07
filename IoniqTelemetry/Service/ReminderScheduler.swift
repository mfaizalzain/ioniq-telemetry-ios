import CorePersistence
import Foundation
@preconcurrency import UserNotifications

/// Daily reminders: a preconditioning nudge at the driver's departure time and an
/// off-peak charging nudge. Both are calendar triggers, re-armed idempotently on
/// every settings change.
enum ReminderScheduler {

    static func scheduleDeparture(hour: Int, minute: Int, enabled: Bool) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [departureId])
        guard enabled else { return }

        scheduleDailyIfAuthorized(
            identifier: departureId,
            title: "Departure time",
            body: "Preconditioning before you leave cuts cold-start losses and gets you more range per kWh.",
            hour: hour,
            minute: minute
        )
    }

    /// Schedules the evening off-peak nudge only when the driver's usual charging
    /// hour actually falls outside 23:00–06:00 — otherwise the reminder is noise.
    static func scheduleOffPeak(enabled: Bool, modalChargeHour: Int?) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [offPeakId])
        guard enabled, let hour = modalChargeHour, !(hour == 23 || (0...5).contains(hour)) else { return }

        let body = String(
            format: "You usually charge at %02d:00 — off-peak rates typically start at 23:00. Charging then could save real money.",
            hour
        )
        scheduleDailyIfAuthorized(
            identifier: offPeakId,
            title: "Off-peak charging",
            body: body,
            hour: 19,
            minute: 0
        )
    }

    private static func scheduleDailyIfAuthorized(
        identifier: String,
        title: String,
        body: String,
        hour: Int,
        minute: Int
    ) {
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            let granted: Bool
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                granted = true
            case .notDetermined:
                granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            case .denied:
                granted = false
            @unknown default:
                granted = false
            }
            guard granted else { return }

            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default

            var components = DateComponents()
            components.hour = hour
            components.minute = minute
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: true)
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
            try? await center.add(request)
        }
    }

    /// The most common hour (0-23) that charge sessions started, over the last 30.
    static func modalChargeHour(from sessions: [ChargeSessionEntity]) -> Int? {
        guard !sessions.isEmpty else { return nil }
        let hours = Dictionary(grouping: sessions.prefix(30)) {
            Calendar.current.component(.hour, from: $0.startTime)
        }
        return hours.max { $0.value.count < $1.value.count }?.key
    }

    private static let departureId = "departure-reminder"
    private static let offPeakId = "off-peak-reminder"
}
