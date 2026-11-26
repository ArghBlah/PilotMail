import Foundation
import SwiftData

/// Your own tags, with a color you choose.
@Model
final class PilotTag {
    @Attribute(.unique) var id: String
    var name: String
    var colorHex: String
    init(name: String, colorHex: String) {
        self.id = UUID().uuidString
        self.name = name
        self.colorHex = colorHex
    }
}

/// A project ("List" in Mail Pilot terms): conversations and to-dos can belong to one.
@Model
final class Project {
    @Attribute(.unique) var id: String
    var name: String
    var colorHex: String
    var archived: Bool = false
    var createdAt: Date = Date()
    init(name: String, colorHex: String) {
        self.id = UUID().uuidString
        self.name = name
        self.colorHex = colorHex
    }
}

enum Priority: Int, CaseIterable, Identifiable {
    case low = 0, normal = 1, high = 2
    var id: Int { rawValue }
    var label: String { ["Low", "Normal", "High"][rawValue] }
    var symbol: String { ["arrow.down", "minus", "exclamationmark"][rawValue] }
}

/// One to-do. It may come from an email (remembering which conversation and message) or stand alone.
@Model
final class TodoItem {
    @Attribute(.unique) var id: String
    var title: String
    var notes: String = ""
    var priorityRaw: Int = 1
    var createdAt: Date = Date()
    var dueDate: Date?
    var remindAt: Date?
    var done: Bool = false
    var doneAt: Date?
    var clearedAt: Date?     // "Clear completed" moves done items to the Completed list
    var deletedAt: Date?     // deleting moves it to Recently Deleted, where it can be restored
    var tagIDs: [String] = []
    var projectID: String?
    var conversationKey: String?    // which conversation it belongs to
    var conversationTitle: String = ""
    var messageID: String?          // which email in that conversation it came from
    var account: String = ""
    var resumeNote: String = ""     // "Where was I?": the next step, written when you stopped
    var resumeNoteAt: Date?
    var focusSeconds: Double = 0    // time spent on it with the focus timer
    var stepsJSON: String = ""      // "Break it down": small steps, saved as JSON (see Steps.swift)
    var repeatJSON: String = ""     // repeating to-do: its RepeatRule as JSON (see RoutineViews.swift)
    var nextRepeatID: String?       // the next one, once this one is done
    var estimateMinutes: Int?       // your guess at how long it takes (see Estimates.swift)
    var blockStart: Date?           // time blocked for it on your calendar
    var blockEnd: Date?
    var energyRaw: Int = 0          // how much energy it takes: 0 not set, 1 low, 2 medium, 3 high (see EnergyContext.swift)
    var placeRaw: String = ""       // where it can be done: computer, phone, errand, home ("" = anywhere)
    var locationText: String = ""   // (6.2) an address or place to go to, for "when to leave" (see Travel.swift)
    var travelRaw: String = ""      // (6.2) how you'll get there: drive, transit, walk, none ("" = your usual)

    init(title: String) {
        self.id = UUID().uuidString
        self.title = title
    }

    var priority: Priority {
        get { Priority(rawValue: priorityRaw) ?? .normal }
        set { priorityRaw = newValue.rawValue }
    }
    var isOverdue: Bool { !done && (dueDate ?? .distantFuture) < Date() }
    /// Still on your lists (not cleared away, not deleted). Done items stay visible, crossed out, until you clear them.
    var isLive: Bool { clearedAt == nil && deletedAt == nil }
}

/// A calendar event you've ticked off. Google and Apple calendars have no "done", so this lives on this Mac.
struct CompletedEvent: Codable, Hashable, Identifiable {
    var id: String { key }
    let key: String          // the event's id in the app
    let title: String
    let start: Date
    let calendarName: String
    var completedAt: Date
    var clearedAt: Date?
}

/// What you've done with a conversation: reminder, set aside, complete, project, tags, notes.
@Model
final class ConversationMeta {
    @Attribute(.unique) var key: String
    var remindAt: Date?        // out of the inbox until this time
    var setAside: Bool = false // out of the inbox with no date
    var completed: Bool = false
    var completedAt: Date?     // for the Done today list
    var projectID: String?
    var tagIDs: [String] = []
    var notes: String = ""
    var cachedTitle: String = ""
    var cachedFrom: String = ""

    init(key: String) { self.key = key }

    var isWaiting: Bool { (remindAt ?? .distantPast) > Date() }
}

/// Several Gmail conversations shown as one (for when someone changes the subject line).
/// Nothing in Gmail changes; this only groups them in this app.
@Model
final class MergeGroup {
    @Attribute(.unique) var id: String
    var title: String
    var memberKeys: [String]   // "account|threadID"
    init(title: String, memberKeys: [String]) {
        self.id = "group|\(UUID().uuidString)"
        self.title = title
        self.memberKeys = memberKeys
    }
}

/// A conversation in the list: one Gmail thread, or a merged group of them.
struct Conversation: Identifiable, Hashable {
    let id: String              // "account|threadID" or "group|…"
    let threads: [MailThread]
    let title: String

    var isMerged: Bool { id.hasPrefix("group|") }
    var latest: MailThread { threads.max { $0.date < $1.date }! }
    var date: Date { latest.date }
    var from: String { latest.from }
    var snippet: String { latest.snippet }
    var unread: Bool { threads.contains(where: \.unread) }
    var messageCount: Int { threads.reduce(0) { $0 + $1.messageCount } }
    var accounts: Set<String> { Set(threads.map(\.account)) }
    var participants: [String] {
        var out: [String] = []
        for t in threads { for p in t.participants where !out.contains(p) { out.append(p) } }
        return out
    }
}
