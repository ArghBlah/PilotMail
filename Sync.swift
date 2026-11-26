import Foundation
import SwiftData
import CryptoKit

// MARK: - Sync across your Macs: what gets sent (7.6)
//
// Every item (a to-do, tag, project, conversation state, merge, or setting) travels as a record:
// when it last changed, a fingerprint of its contents, and the contents. Each Mac writes one file holding
// every record it knows about, and reads the other Macs' files. For each item the newest change wins, one
// item at a time, so editing different to-dos on two Macs never loses either change.
// Lists like VIPs or blocked senders sync one entry at a time too, so adding to them on two Macs keeps both.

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

/// What this Mac last knew about each item, so it can tell what you've changed since.
struct SyncLedger: Codable {
    var entries: [String: [String: SyncLedgerEntry]] = [:]
    var uploaded = ""     // fingerprint of the last file sent
}

enum SyncKind: String, CaseIterable { case todo, tag, project, meta, group, setting }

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

// MARK: - Settings

/// A saved setting's value, in a form that always comes out the same (so its fingerprint does too).
indirect enum PlistValue: Codable, Equatable {
    case b(Bool), i(Int64), d(Double), s(String), t(Int64), x(Data), a([PlistValue]), m([String: PlistValue])

    init?(_ v: Any) {
        switch v {
        case let s as String: self = .s(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { self = .b(n.boolValue) }
            else if CFNumberIsFloatType(n) { self = .d(n.doubleValue) }
            else { self = .i(n.int64Value) }
        case let d as Date: self = .t(SyncTime.ms(d))
        case let x as Data: self = .x(x)
        case let a as [Any]: self = .a(a.compactMap { PlistValue($0) })
        case let m as [String: Any]: self = .m(m.compactMapValues { PlistValue($0) })
        default: return nil
        }
    }

    var object: Any {
        switch self {
        case .b(let v): return v
        case .i(let v): return Int(v)
        case .d(let v): return v
        case .s(let v): return v
        case .t(let v): return SyncTime.date(v)
        case .x(let v): return v
        case .a(let v): return v.map(\.object)
        case .m(let v): return v.mapValues(\.object)
        }
    }
}

struct LocalRecord { let h: String; let d: String }

enum SyncSettingsList {
    /// Settings that belong to one Mac only: accounts, window sizes, what's been downloaded or worked out here,
    /// and histories each Mac keeps for itself.
    static let skip: Set<String> = [
        "accounts", "settingsPage", "mailListWidth", "todoPanelWidth", "expandedFolderAccounts", "toldAboutMenuBar",
        "morningShown", "eveningShown", "checkInsStarted", "needsDateOpen", "deliveredUntil", "spamFilterSeeded",
        "contactHarvested", "contactBook", "contactForgotten", "hasMailDownloads", "useAppleCalendar", "apple",
        "focusRecords", "completedEvents", "waitingOn", "pendingTracks", "dismissedWaiting", "stalledSnooze",
        "consideredSeries", "passedTrayOpen", "goodFitsFolded", "cascadePlanPanel"
    ]
    static let skipPrefixes = ["NS", "Apple", "com.apple", "AK", "Web", "_", "MSApp", "SU", "SwiftUI", "KB", "PK",
                               "TSM", "ViewBridge", "CK", "UI", "settingsPart.", "sync", "brief|"]

    enum Form { case list, json }
    /// Lists that sync one entry at a time (and how each is saved).
    static let elements: [String: Form] = [
        "blockedSenders": .list, "allowedSenders": .list, "notReceipts": .list, "alwaysReceipts": .list,
        "screenerLetIn": .list, "screenerKeptOut": .list, "screenerKnown": .list,
        "remoteOKSenders": .list, "remoteOKDomains": .list, "remoteOKMessages": .list,
        "hardSenders": .list, "hardThreads": .list, "notRoutineSeries": .list, "hiddenCalendars": .list,
        "focusAccounts": .list,
        "vipSenders": .json, "vipThreads": .json, "notNewsletters": .json, "alwaysNewsletters": .json
    ]
    static let sep = "\u{1F}"

    static func syncs(_ key: String) -> Bool {
        !skip.contains(key) && !key.contains("|") && !key.contains("#")
            && !skipPrefixes.contains(where: { key.hasPrefix($0) })
    }

    static func strings(_ value: Any?, _ form: Form) -> [String] {
        switch form {
        case .list: return value as? [String] ?? []
        case .json: return (value as? Data).flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        }
    }

    /// This Mac's settings, as records.
    static func local() -> [String: LocalRecord] {
        let d = UserDefaults.standard
        guard let id = Bundle.main.bundleIdentifier, let domain = d.persistentDomain(forName: id) else { return [:] }
        var out: [String: LocalRecord] = [:]
        for (key, value) in domain where syncs(key) {
            if let form = elements[key] {
                for e in strings(value, form) { out[key + sep + e] = LocalRecord(h: "1", d: "1") }
            } else if let pv = PlistValue(value), let text = SyncCoding.text(pv), text.utf8.count < 256_000 {
                out[key] = LocalRecord(h: SyncCoding.hash(text), d: text)
            }
        }
        return out
    }

    /// Writes settings from your other Macs into this Mac's settings.
    static func apply(_ records: [String: SyncRecord]) {
        let d = UserDefaults.standard
        var listChanges: [String: [(String, Bool)]] = [:]
        for (id, r) in records {
            if let range = id.range(of: sep) {
                listChanges[String(id[..<range.lowerBound]), default: []].append((String(id[range.upperBound...]), r.d != nil))
            } else if let text = r.d, let pv = SyncCoding.decode(PlistValue.self, text) {
                d.set(pv.object, forKey: id)
            } else if r.d == nil {
                d.removeObject(forKey: id)
            }
        }
        for (key, changes) in listChanges {
            let form = elements[key] ?? .list
            var list = strings(d.object(forKey: key), form)
            for (entry, present) in changes {
                if present { if !list.contains(entry) { list.append(entry) } } else { list.removeAll { $0 == entry } }
            }
            switch form {
            case .list: d.set(list, forKey: key)
            case .json: if let data = try? JSONEncoder().encode(list) { d.set(data, forKey: key) }
            }
        }
    }
}

// MARK: - Everything on this Mac

@MainActor
struct LocalState {
    var records: [SyncKind: [String: LocalRecord]] = [:]
    var todos: [String: TodoItem] = [:]
    var tags: [String: PilotTag] = [:]
    var projects: [String: Project] = [:]
    var metas: [String: ConversationMeta] = [:]
    var groups: [String: MergeGroup] = [:]

    private static func record<T: Encodable>(_ dto: T) -> LocalRecord? {
        SyncCoding.text(dto).map { LocalRecord(h: SyncCoding.hash($0), d: $0) }
    }

    init(context: ModelContext, settings: Bool) {
        var recs: [SyncKind: [String: LocalRecord]] = [:]
        for t in (try? context.fetch(FetchDescriptor<TodoItem>())) ?? [] {
            todos[t.id] = t; recs[.todo, default: [:]][t.id] = Self.record(TodoDTO(t))
        }
        for t in (try? context.fetch(FetchDescriptor<PilotTag>())) ?? [] {
            tags[t.id] = t; recs[.tag, default: [:]][t.id] = Self.record(TagDTO(t))
        }
        for p in (try? context.fetch(FetchDescriptor<Project>())) ?? [] {
            projects[p.id] = p; recs[.project, default: [:]][p.id] = Self.record(ProjectDTO(p))
        }
        for m in (try? context.fetch(FetchDescriptor<ConversationMeta>())) ?? [] {
            metas[m.key] = m; recs[.meta, default: [:]][m.key] = Self.record(MetaDTO(m))
        }
        for g in (try? context.fetch(FetchDescriptor<MergeGroup>())) ?? [] {
            groups[g.id] = g; recs[.group, default: [:]][g.id] = Self.record(GroupDTO(g))
        }
        if settings { recs[.setting] = SyncSettingsList.local() }
        records = recs
    }

    /// Brings other Macs' changes into this Mac's to-dos, tags, projects, conversations and merges.
    /// Returns "kind|id" for each one it brought in.
    mutating func apply(_ changes: [SyncKind: [String: SyncRecord]], context: ModelContext, model: AppModel) -> Set<String> {
        var done: Set<String> = []
        var touchedTodos: [TodoItem] = [], goneTodos: [String] = []
        var touchedMetas: [ConversationMeta] = [], goneMetas: [String] = []

        for (id, r) in changes[.tag] ?? [:] {
            if let text = r.d {
                guard let dto = SyncCoding.decode(TagDTO.self, text) else { continue }
                if let t = tags[id] { dto.apply(to: t) } else {
                    let t = PilotTag(name: dto.name, colorHex: dto.colorHex); t.id = id
                    context.insert(t); tags[id] = t
                }
            } else if let t = tags[id] { context.delete(t); tags[id] = nil }
            done.insert("tag|\(id)")
        }
        for (id, r) in changes[.project] ?? [:] {
            if let text = r.d {
                guard let dto = SyncCoding.decode(ProjectDTO.self, text) else { continue }
                if let p = projects[id] { dto.apply(to: p) } else {
                    let p = Project(name: dto.name, colorHex: dto.colorHex); p.id = id
                    dto.apply(to: p); context.insert(p); projects[id] = p
                }
            } else if let p = projects[id] { context.delete(p); projects[id] = nil }
            done.insert("project|\(id)")
        }
        for (id, r) in changes[.group] ?? [:] {
            if let text = r.d {
                guard let dto = SyncCoding.decode(GroupDTO.self, text) else { continue }
                if let g = groups[id] { dto.apply(to: g) } else {
                    let g = MergeGroup(title: dto.title, memberKeys: dto.memberKeys); g.id = id
                    context.insert(g); groups[id] = g
                }
            } else if let g = groups[id] { context.delete(g); groups[id] = nil }
            done.insert("group|\(id)")
        }
        for (id, r) in changes[.meta] ?? [:] {
            if let text = r.d {
                guard let dto = SyncCoding.decode(MetaDTO.self, text) else { continue }
                let m: ConversationMeta
                if let existing = metas[id] { m = existing } else {
                    m = ConversationMeta(key: id); context.insert(m); metas[id] = m
                }
                dto.apply(to: m); touchedMetas.append(m)
            } else if let m = metas[id] { context.delete(m); metas[id] = nil; goneMetas.append(id) }
            done.insert("meta|\(id)")
        }
        for (id, r) in changes[.todo] ?? [:] {
            if let text = r.d {
                guard let dto = SyncCoding.decode(TodoDTO.self, text) else { continue }
                let t: TodoItem
                if let existing = todos[id] { t = existing } else {
                    t = TodoItem(title: dto.title); t.id = id; context.insert(t); todos[id] = t
                }
                dto.apply(to: t); touchedTodos.append(t)
            } else if let t = todos[id] { context.delete(t); todos[id] = nil; goneTodos.append(id) }
            done.insert("todo|\(id)")
        }

        guard !done.isEmpty else { return done }
        try? context.save()
        model.loadLocal()
        // Reminders for what arrived, and none for what's gone.
        for t in touchedTodos { model.scheduleTodo(t) }
        for id in goneTodos { Notifier.cancel(id: "todo-remind|\(id)"); Notifier.cancel(id: "todo-due|\(id)") }
        for m in touchedMetas {
            if let r = m.remindAt, r > Date() {
                Notifier.schedule(id: "conv|\(m.key)", title: "Reminder: \(m.cachedFrom)", body: m.cachedTitle, at: r)
            } else { Notifier.cancel(id: "conv|\(m.key)") }
        }
        for key in goneMetas { Notifier.cancel(id: "conv|\(key)") }
        return done
    }
}
