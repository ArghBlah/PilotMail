import Foundation
import CryptoKit

// MARK: - Sync: the shared file format (7.6, split out for the iPhone in iPhone 3.0)
//
// Used by the Mac and the iPhone, so both write exactly the same records. Change it on one, and both change.
// Every item (a to-do, tag, project, conversation state, merge, or setting) travels as a record:
// when it last changed, a fingerprint of its contents, and the contents. Each device writes one file holding
// every record it knows about, and reads the others' files. For each item the newest change wins, one
// item at a time, so editing different to-dos on two devices never loses either change.

struct SyncRecord: Codable, Equatable {
    var s: Int64          // when it last changed, in milliseconds since 1970 (0 = from before sync was set up)
    var h: String         // fingerprint of the contents ("" = deleted)
    var d: String?        // the contents as JSON (nil when deleted)
}

struct SyncFile: Codable {
    var version = 1
    var device: String
    var name: String
    var written: Int64
    var records: [String: [String: SyncRecord]]
}

struct SyncLedgerEntry: Codable { var h: String; var s: Int64 }

/// One item as this device has it now: its fingerprint and its contents.
struct LocalRecord { let h: String; let d: String }

/// What this Mac last knew about each item, so it can tell what you've changed since.
struct SyncLedger: Codable {
    var entries: [String: [String: SyncLedgerEntry]] = [:]
    var uploaded = ""     // fingerprint of the last file sent
}

enum SyncKind: String, CaseIterable { case todo, tag, project, meta, group, setting, snooze }

enum SyncTime {
    static func ms(_ d: Date) -> Int64 { Int64((d.timeIntervalSince1970 * 1000).rounded()) }
    static func opt(_ d: Date?) -> Int64? { d.map { ms($0) } }
    static func date(_ m: Int64) -> Date { Date(timeIntervalSince1970: Double(m) / 1000) }
    static func date(_ m: Int64?) -> Date? { m.map { date($0) } }
    static var now: Int64 { ms(Date()) }
}

enum SyncCoding {
    static func text<T: Encodable>(_ v: T) -> String? {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? e.encode(v)).flatMap { String(data: $0, encoding: .utf8) }
    }
    static func decode<T: Decodable>(_ type: T.Type, _ text: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(text.utf8))
    }
    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - The items, as plain values

struct TodoDTO: Codable {
    var id, title, notes: String
    var priorityRaw: Int
    var createdAt: Int64
    var dueDate, remindAt, doneAt, clearedAt, deletedAt, resumeNoteAt, blockStart, blockEnd: Int64?
    var done: Bool
    var tagIDs: [String]
    var projectID, conversationKey, messageID, nextRepeatID: String?
    var conversationTitle, account, resumeNote, stepsJSON, repeatJSON, placeRaw, locationText, travelRaw: String
    var focusMs: Int64
    var estimateMinutes: Int?
    var energyRaw: Int

    init(_ t: TodoItem) {
        id = t.id; title = t.title; notes = t.notes; priorityRaw = t.priorityRaw
        createdAt = SyncTime.ms(t.createdAt)
        dueDate = SyncTime.opt(t.dueDate); remindAt = SyncTime.opt(t.remindAt); doneAt = SyncTime.opt(t.doneAt)
        clearedAt = SyncTime.opt(t.clearedAt); deletedAt = SyncTime.opt(t.deletedAt)
        resumeNoteAt = SyncTime.opt(t.resumeNoteAt); blockStart = SyncTime.opt(t.blockStart); blockEnd = SyncTime.opt(t.blockEnd)
        done = t.done; tagIDs = t.tagIDs
        projectID = t.projectID; conversationKey = t.conversationKey; messageID = t.messageID; nextRepeatID = t.nextRepeatID
        conversationTitle = t.conversationTitle; account = t.account; resumeNote = t.resumeNote
        stepsJSON = t.stepsJSON; repeatJSON = t.repeatJSON; placeRaw = t.placeRaw
        locationText = t.locationText; travelRaw = t.travelRaw
        focusMs = Int64((t.focusSeconds * 1000).rounded())
        estimateMinutes = t.estimateMinutes; energyRaw = t.energyRaw
    }

    func apply(to t: TodoItem) {
        t.title = title; t.notes = notes; t.priorityRaw = priorityRaw
        t.createdAt = SyncTime.date(createdAt)
        t.dueDate = SyncTime.date(dueDate); t.remindAt = SyncTime.date(remindAt); t.doneAt = SyncTime.date(doneAt)
        t.clearedAt = SyncTime.date(clearedAt); t.deletedAt = SyncTime.date(deletedAt)
        t.resumeNoteAt = SyncTime.date(resumeNoteAt); t.blockStart = SyncTime.date(blockStart); t.blockEnd = SyncTime.date(blockEnd)
        t.done = done; t.tagIDs = tagIDs
        t.projectID = projectID; t.conversationKey = conversationKey; t.messageID = messageID; t.nextRepeatID = nextRepeatID
        t.conversationTitle = conversationTitle; t.account = account; t.resumeNote = resumeNote
        t.stepsJSON = stepsJSON; t.repeatJSON = repeatJSON; t.placeRaw = placeRaw
        t.locationText = locationText; t.travelRaw = travelRaw
        t.focusSeconds = Double(focusMs) / 1000
        t.estimateMinutes = estimateMinutes; t.energyRaw = energyRaw
    }
}

struct TagDTO: Codable {
    var id, name, colorHex: String
    init(_ t: PilotTag) { id = t.id; name = t.name; colorHex = t.colorHex }
    func apply(to t: PilotTag) { t.name = name; t.colorHex = colorHex }
}

struct ProjectDTO: Codable {
    var id, name, colorHex: String
    var archived: Bool
    var createdAt: Int64
    init(_ p: Project) { id = p.id; name = p.name; colorHex = p.colorHex; archived = p.archived; createdAt = SyncTime.ms(p.createdAt) }
    func apply(to p: Project) { p.name = name; p.colorHex = colorHex; p.archived = archived; p.createdAt = SyncTime.date(createdAt) }
}

struct MetaDTO: Codable {
    var key: String
    var remindAt, completedAt: Int64?
    var setAside, completed: Bool
    var projectID: String?
    var tagIDs: [String]
    var notes, cachedTitle, cachedFrom: String
    init(_ m: ConversationMeta) {
        key = m.key; remindAt = SyncTime.opt(m.remindAt); completedAt = SyncTime.opt(m.completedAt)
        setAside = m.setAside; completed = m.completed; projectID = m.projectID; tagIDs = m.tagIDs
        notes = m.notes; cachedTitle = m.cachedTitle; cachedFrom = m.cachedFrom
    }
    func apply(to m: ConversationMeta) {
        m.remindAt = SyncTime.date(remindAt); m.completedAt = SyncTime.date(completedAt)
        m.setAside = setAside; m.completed = completed; m.projectID = projectID; m.tagIDs = tagIDs
        m.notes = notes; m.cachedTitle = cachedTitle; m.cachedFrom = cachedFrom
    }
}

struct GroupDTO: Codable {
    var id, title: String
    var memberKeys: [String]
    init(_ g: MergeGroup) { id = g.id; title = g.title; memberKeys = g.memberKeys }
    func apply(to g: MergeGroup) { g.title = title; g.memberKeys = memberKeys }
}

/// A snoozed conversation synchronized across Mac and iPhone.
struct SnoozeDTO: Codable {
    var id, account, subject, from, fromAddress, snippet: String
    var threadID: String?
    var unsnoozeAt, date: Int64
    var messageCount: Int

    init(_ s: SnoozedMail) {
        id = s.id
        account = s.account
        threadID = s.threadID
        subject = s.subject
        from = s.from
        fromAddress = s.fromAddress
        snippet = s.snippet
        unsnoozeAt = SyncTime.ms(s.unsnoozeAt)
        date = SyncTime.ms(s.date)
        messageCount = s.messageCount
    }

    var mail: SnoozedMail {
        SnoozedMail(
            id: id,
            account: account,
            threadID: threadID,
            subject: subject,
            from: from,
            fromAddress: fromAddress,
            snippet: snippet,
            unsnoozeAt: SyncTime.date(unsnoozeAt),
            messageCount: messageCount,
            date: SyncTime.date(date)
        )
    }
}
