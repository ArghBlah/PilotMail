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

    /// Batching configuration for notification summaries (helps reduce interruption for ADHD/autism users).
    struct BatchConfig {
        static var enabled: Bool {
            UserDefaults.standard.bool(forKey: "notificationBatching")
        }
        static var interval: TimeInterval {
            let v = UserDefaults.standard.double(forKey: "notificationBatchInterval")
            return v > 0 ? v : 300.0
        }
        static var maxSummary: Int {
            let v = UserDefaults.standard.integer(forKey: "notificationBatchMaxSummary")
            return v > 0 ? v : 3
        }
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

    /// Sends a notification immediately, with optional batching for non-urgent notifications.
    /// If batching is enabled and the notification is quiet/normal, it may be grouped with others.
    static func now(title: String, body: String, level: Level = .normal, group: Group? = nil) {
        if level == .urgent || !BatchConfig.enabled {
            let content = make(title: title, body: body, level: level, group: group)
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
            return
        }

        let batchKey = group?.rawValue ?? "default"
        Task { @MainActor in
            addToBatch(title: title, body: body, level: level, group: group, batchKey: batchKey)
        }
    }

    @MainActor private static var batchBuffers: [String: [(title: String, body: String, level: Level, group: Group?)]] = [:]
    @MainActor private static var batchTimers: [String: Task<Void, Never>] = [:]

    @MainActor
    private static func addToBatch(title: String, body: String, level: Level, group: Group?, batchKey: String) {
        var buffer = batchBuffers[batchKey] ?? []
        buffer.append((title, body, level, group))
        batchBuffers[batchKey] = buffer

        let maxSummary = max(1, BatchConfig.maxSummary)
        let interval = max(1, BatchConfig.interval)

        if buffer.count >= maxSummary {
            sendBatch(for: batchKey)
            return
        }

        if batchTimers[batchKey] == nil {
            batchTimers[batchKey] = Task { @MainActor in
                try? await Task.sleep(for: .seconds(interval), tolerance: .seconds(min(15, interval * 0.1)))
                guard !Task.isCancelled else { return }
                sendBatch(for: batchKey)
            }
        }
    }

    @MainActor
    private static func sendBatch(for batchKey: String) {
        batchTimers.removeValue(forKey: batchKey)?.cancel()
        guard let buffer = batchBuffers.removeValue(forKey: batchKey), !buffer.isEmpty else { return }

        if buffer.count == 1 {
            // Single notification, send normally
            let n = buffer[0]
            let content = make(title: n.title, body: n.body, level: n.level, group: n.group)
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        } else {
            // Multiple notifications - send as a summary
            let groupName = buffer.first?.group?.rawValue.capitalized ?? "Pilot Mail"
            let title = "\(buffer.count) \(groupName) updates"
            let body = buffer.prefix(3).map { "• \($0.body)" }.joined(separator: "\n")
                + (buffer.count > 3 ? "\n…and \(buffer.count - 3) more" : "")

            let content = make(title: title, body: body, level: .normal, group: buffer.first?.group)
            content.categoryIdentifier = "BATCH_SUMMARY"
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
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
