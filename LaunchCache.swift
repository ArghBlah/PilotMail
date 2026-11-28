import Foundation
import AppKit

// MARK: - What was on screen last time (for an instant launch)
//
// When the app opens, your inbox, Upcoming, Set Aside and calendar appear straight away from this copy,
// then fresh mail and events replace them a moment later. Kept in Pilot Mail's private folder on this Mac.

struct LaunchSnapshot: Codable, Sendable {
    var version = 1
    var inbox: [MailThread] = []
    var reminders: [MailThread] = []
    var aside: [MailThread] = []
    var sent: [MailThread] = []
    var events: [CalEvent] = []
    var summaries: [MailThread] = []     // Gmail's own versions, so unchanged ones aren't downloaded again
}

enum LaunchCache {
    private static let file: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("PilotMail", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("launch.json")
    }()
    private static let writer = DispatchQueue(label: "PilotMail.launchCache", qos: .utility)

    static func load() -> LaunchSnapshot? {
        guard let data = try? Data(contentsOf: file),
              let s = try? JSONDecoder().decode(LaunchSnapshot.self, from: data), s.version == 1 else { return nil }
        return s
    }

    /// Writes in the background (in order), or right away when the app is quitting.
    static func save(_ s: LaunchSnapshot, waitUntilWritten: Bool = false) {
        let url = file
        let work: @Sendable () -> Void = {
            guard let data = try? JSONEncoder().encode(s) else { return }
            try? data.write(to: url, options: .atomic)
        }
        if waitUntilWritten { writer.sync(execute: work) } else { writer.async(execute: work) }
    }

    static func clear() {
        let url = file
        writer.sync { try? FileManager.default.removeItem(at: url) }
    }
}

// MARK: - Gmail summaries already downloaded

/// Each Gmail conversation has a change marker (historyId). If it's the same as last time, nothing in the
/// conversation changed, so the summary we already have is used instead of downloading it again.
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
            // (8.3) Full: drop the oldest quarter, rather than everything (which made the next check fetch it all again).
            if items.count > 4000 {
                for old in items.values.sorted(by: { $0.date < $1.date }).prefix(1000) { items[old.id] = nil }
            }
            items[t.id] = t
        }
    }

    func seed(_ list: [MailThread]) { for t in list { put(t) } }

    /// The ones worth keeping for next launch.
    func entries(for ids: Set<String>) -> [MailThread] {
        lock.withLock { ids.compactMap { items[$0] } }
    }
}

// MARK: - Is the app in front?

/// Whether Pilot Mail is the app you're using, so animations can rest while it's in the background.
@MainActor @Observable
final class AppActivity {
    static let shared = AppActivity()
    private(set) var isActive = true

    private init() {
        isActive = NSApplication.shared.isActive
        let nc = NotificationCenter.default
        nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppActivity.shared.isActive = true }
        }
        nc.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppActivity.shared.isActive = false }
        }
    }
}
