import Foundation
import UserNotifications

/// Mac notifications for reminders and for snoozed items coming back.
enum Notifier {
    /// (8.0) How much a notification should interrupt you.
    enum Level {
        /// Arrives without a sound and waits in Notification Center: "mail delivered", "still checking".
        case quiet
        /// The usual: a banner and a sound.
        case normal
        /// Things you asked to be told about at a set time (to-do reminders, due now, time to leave).
        /// They can come through a Focus, if you allow that in System Settings → Notifications → Pilot Mail.
        case urgent

        var interruption: UNNotificationInterruptionLevel {
            switch self {
            case .quiet: return .passive
            case .normal: return .active
            case .urgent: return .timeSensitive
            }
        }
        /// Which one macOS shows first when several are stacked.
        var relevance: Double {
            switch self {
            case .quiet: return 0.1
            case .normal: return 0.5
            case .urgent: return 1
            }
        }
    }

    /// (8.0) Notifications are stacked by kind in Notification Center.
    enum Group: String {
        case mail, todos, calendar, focus, day
    }

    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
    }

    static func schedule(id: String, title: String, body: String, at date: Date, level: Level = .normal, group: Group? = nil) {
        cancel(id: id)
        guard date > Date() else { return }
        let content = make(title: title, body: body, level: level, group: group)
        // (8.6) Seconds too: without them it was due at the start of the minute, so one set for later in the
        // current minute never came, and others came up to a minute early.
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }

    static func cancel(id: String) {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [id])
    }

    static func now(title: String, body: String, level: Level = .normal, group: Group? = nil) {
        let content = make(title: title, body: body, level: level, group: group)
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }

    private static func make(title: String, body: String, level: Level, group: Group?) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = level == .quiet ? nil : .default
        content.interruptionLevel = level.interruption
        content.relevanceScore = level.relevance
        if let group { content.threadIdentifier = group.rawValue }
        return content
    }
}
