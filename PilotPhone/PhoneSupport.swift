import Foundation
import UserNotifications

// MARK: - Pieces the shared mail files expect (iPhone 1.0)
//
// The iPhone app shares the Mac's mail engine files (Gmail, iCloud, MIME, Keychain) without changing them.
// Those files lean on a few things that live in Mac-only files; these are the iPhone's versions.

/// Each Gmail conversation has a change marker (historyId). If it's the same as last time, the summary we
/// already have is used instead of downloading it again. (Same as the Mac's, in LaunchCache.swift.)
final class SummaryCache: @unchecked Sendable {
    static let shared = SummaryCache()
    private let lock = NSLock()
    private var items: [String: MailThread] = [:]      // "account|threadID" -> summary

    func get(_ key: String, history: String) -> MailThread? {
        lock.withLock { items[key].flatMap { $0.historyID == history ? $0 : nil } }
    }

    func put(_ t: MailThread) {
        guard !t.historyID.isEmpty else { return }
        lock.withLock {
            // Drop the oldest quarter when full (matching macOS LaunchCache) instead of wiping the whole cache.
            if items.count > 2000 {
                for old in items.values.sorted(by: { $0.date < $1.date }).prefix(500) { items[old.id] = nil }
            }
            items[t.id] = t
        }
    }

    func seed(_ list: [MailThread]) { for t in list { put(t) } }

    /// (8.6.1) The copies already here for these conversations (same as the Mac's): shown when a
    /// conversation fails to load, so it doesn't drop out of the list.
    func entries(for ids: Set<String>) -> [MailThread] {
        lock.withLock { ids.compactMap { items[$0] } }
    }
}

/// A draft on a mail server. (Same as the Mac's, in Drafts.swift. Drafts come to the iPhone in a later phase.)
struct RemoteDraft: Sendable, Equatable {
    let id: String
    let version: String
}

/// A draft's contents. (Same as the Mac's, in Drafts.swift.)
struct RemoteDraftContent: Sendable {
    let message: MailMessage
    let text: String?
    let bcc: String
    let replyThreadID: String?
}

// MARK: - The 7-day limit

/// Apple's free developer sign-in lets an app you build yourself open for 7 days. The exact moment is written
/// inside the app (its "provisioning profile"), so Pilot Mail can tell you before it happens.
enum PhoneExpiry {
    /// When this install stops opening. nil in the Simulator, which has no limit.
    static let date: Date? = read()

    private static func read() -> Date? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>", range: start.lowerBound..<text.endIndex),
              let xml = String(text[start.lowerBound..<end.upperBound]).data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any]
        else { return nil }
        return plist["ExpirationDate"] as? Date
    }

    /// Two days or less to go.
    static var isSoon: Bool {
        guard let date else { return false }
        return date.timeIntervalSinceNow < 2 * 24 * 3600
    }

    /// Final two hours before expiration (banner re-appears even if dismissed earlier).
    static var isFinalHours: Bool {
        guard let date else { return false }
        return date.timeIntervalSinceNow < 2 * 3600
    }

    /// "Renew Pilot Mail tomorrow", "… in 2 days".
    static var soonTitle: String {
        guard let date else { return "" }
        if date < Date() { return "Pilot Mail needs renewing now" }
        return "Renew Pilot Mail \(date.formatted(.relative(presentation: .named)))"
    }

    /// Two reminders: a day before, and two hours before. Set again every time the app opens,
    /// so a fresh install from Xcode always gets fresh reminders.
    static func scheduleReminders() async {
        let center = UNUserNotificationCenter.current()
        let ids = ["pilot-expiry-day", "pilot-expiry-hours"]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        guard let date, date > Date() else { return }
        let allowed = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard allowed else { return }

        let plan: [(String, TimeInterval, String)] = [
            (ids[0], 24 * 3600, "Pilot Mail stops opening tomorrow. Plug your iPhone into your Mac, open the project in Xcode, choose your iPhone and press Run. It takes about a minute."),
            (ids[1], 2 * 3600, "Pilot Mail stops opening in 2 hours. Plug your iPhone into your Mac and press Run in Xcode to renew it for another week.")
        ]
        for (id, before, body) in plan {
            var when = date.addingTimeInterval(-before)
            // Not in the middle of the night: move a too-early reminder to 8 in the morning.
            let hour = Calendar.current.component(.hour, from: when)
            if hour < 8, let morning = Calendar.current.date(bySettingHour: 8, minute: 0, second: 0, of: when), morning < date {
                when = morning
            }
            guard when > Date() else { continue }
            let content = UNMutableNotificationContent()
            content.title = "Time to renew Pilot Mail"
            content.body = body
            content.sound = .default
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: when)
            let request = UNNotificationRequest(identifier: id, content: content,
                                                trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
            try? await center.add(request)
        }
    }
}

/// Tracks whether the user dismissed the in-app renewal banner for the current 7-day install.
/// Dismissal persists across launches until the final 2 hours before expiration, and resets automatically
/// on the next Xcode install (which carries a new provisioning ExpirationDate).
@MainActor @Observable
final class PhoneExpiryBannerState {
    static let shared = PhoneExpiryBannerState()
    private static let key = "phoneRenewDismissedFor"

    private var dismissedExpiry: Int = UserDefaults.standard.integer(forKey: PhoneExpiryBannerState.key)
    private var dismissedFinalHours = false

    private init() {}

    var shouldShow: Bool {
        guard PhoneExpiry.isSoon, let exp = PhoneExpiry.date else { return false }
        if PhoneExpiry.isFinalHours { return !dismissedFinalHours }
        return dismissedExpiry != Int(exp.timeIntervalSince1970)
    }

    func dismiss() {
        if PhoneExpiry.isFinalHours {
            dismissedFinalHours = true
        } else if let exp = PhoneExpiry.date {
            let stamp = Int(exp.timeIntervalSince1970)
            dismissedExpiry = stamp
            UserDefaults.standard.set(stamp, forKey: Self.key)
        }
    }
}
