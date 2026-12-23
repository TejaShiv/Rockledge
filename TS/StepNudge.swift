import Foundation
import UserNotifications

/// One nudge a day, in the evening, while there is still time to walk.
///
/// It reuses the identifier the retired nightly reminder used. Adding with
/// the same identifier replaces, so this both installs the nudge and evicts
/// whatever an older build left pending under that name.
///
/// Costs exactly one of the sixty-four pending notifications iOS allows,
/// because a repeating calendar trigger is held as a single request however
/// many times it fires. See `NotificationCensus`.
nonisolated enum StepNudge {
    static let identifier = "dailyStepReminder"
    static let hour = 20
    static let minute = 0

    static func apply() async {
        let center = UNUserNotificationCenter.current()

        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }

        let content = UNMutableNotificationContent()
        content.title = "Steps"
        content.body = "See if you have hit 10k today."
        content.sound = .default

        var parts = DateComponents()
        parts.hour = hour
        parts.minute = minute

        try? await center.add(
            UNNotificationRequest(
                identifier: identifier,
                content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: true)
            )
        )
    }
}
