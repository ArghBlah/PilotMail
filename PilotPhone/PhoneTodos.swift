import SwiftUI
import SwiftData
import UIKit
import UserNotifications
import AuthenticationServices

// MARK: - To-dos on the iPhone (iPhone 3.0)
//
// The same to-dos, tags and projects as your Mac, kept in step through your own Google Drive or Dropbox
// (Settings → Sync on both). The iPhone keeps its own copy, so everything works without a signal;
// changes go up about 15 seconds after you make them, when you open Pilot Mail, every 2 minutes while it's open,
// and when you leave it. For each to-do the newest change wins, the same as between Macs.
// The iPhone shows up on your Mac's Settings → Sync as "iPhone".

enum PhoneStore {
    /// The iPhone's own database (the same kinds of items as the Mac's).
    @MainActor static let container: ModelContainer = {
        let schema = Schema([TodoItem.self, PilotTag.self, Project.self, ConversationMeta.self, MergeGroup.self])
        if let c = try? ModelContainer(for: schema, configurations: [ModelConfiguration("PilotPhone", schema: schema)]) {
            return c
        }
        // Should never happen; if it does, Pilot Mail still opens (and sync brings your to-dos back).
        return try! ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
    }()
}

/// What you type in the to-do editor, applied when you tap Save.
struct TodoForm {
    var title = ""
    var notes = ""
    var hasDue = false
    var due = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: Date()) ?? Date()
    var hasRemind = false
    var remind = Date().addingTimeInterval(3600)
    var priority = Priority.normal
    var projectID: String?
    var tagIDs: [String] = []
    var steps: [TodoStep] = []
    var repeatRule: RepeatRule?
    // When it comes from an email
    var conversationKey: String?
    var conversationTitle = ""
    var account = ""

    init() {}

    init(_ t: TodoItem) {
        title = t.title; notes = t.notes
        hasDue = t.dueDate != nil; if let d = t.dueDate { due = d }
        hasRemind = t.remindAt != nil; if let r = t.remindAt { remind = r }
        priority = t.priority; projectID = t.projectID; tagIDs = t.tagIDs
        steps = t.phoneSteps; repeatRule = t.phoneRepeatRule
        conversationKey = t.conversationKey; conversationTitle = t.conversationTitle; account = t.account
    }

    /// A to-do for an email you're reading.
    static func from(_ t: MailThread) -> TodoForm {
        var f = TodoForm()
        f.title = t.subject.isEmpty ? "Follow up" : "Reply: \(t.subject)"
        f.conversationKey = t.id
        f.conversationTitle = t.subject
        f.account = t.account
        return f
    }

    func apply(to t: TodoItem) {
        t.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        t.notes = notes
        t.dueDate = hasDue ? due : nil
        t.remindAt = hasRemind ? remind : nil
        t.priority = priority
        t.projectID = projectID
        t.tagIDs = tagIDs
        t.phoneSteps = steps.filter { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        t.phoneRepeatRule = repeatRule
        t.conversationKey = conversationKey
        t.conversationTitle = conversationTitle
        t.account = account
    }
}

// The Mac keeps these in Mac-only files (Steps.swift, RoutineViews.swift); the stored text is the same.
extension TodoItem {
    var phoneSteps: [TodoStep] {
        get {
            guard !stepsJSON.isEmpty, let d = stepsJSON.data(using: .utf8),
                  let s = try? JSONDecoder().decode([TodoStep].self, from: d) else { return [] }
            return s
        }
        set {
            stepsJSON = newValue.isEmpty ? "" : (try? String(data: JSONEncoder().encode(newValue), encoding: .utf8)) ?? ""
        }
    }

    var phoneRepeatRule: RepeatRule? {
        get {
            guard !repeatJSON.isEmpty, let d = repeatJSON.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(RepeatRule.self, from: d)
        }
        set {
            repeatJSON = newValue.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
    }

    /// Due before today and not done: shown calmly under "Needs a new date" (the same as the Mac).
    var phoneNeedsNewDate: Bool {
        guard !done, isLive, let d = dueDate else { return false }
        return d < Calendar.current.startOfDay(for: Date())
    }
}

/// One small step of a to-do. (The same as the Mac's, in Steps.swift.)
struct TodoStep: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var text: String
    var done = false
}

@MainActor @Observable
final class PhoneTodos {
    static let shared = PhoneTodos()
    static let alertsKey = "phoneTodoAlerts"

    private(set) var todos: [TodoItem] = []
    private(set) var tags: [PilotTag] = []
    private(set) var projects: [Project] = []
    private(set) var metas: [String: ConversationMeta] = [:]

    @ObservationIgnored let context = PhoneStore.container.mainContext

    private init() { reload() }

    func reload() {
        todos = (try? context.fetch(FetchDescriptor<TodoItem>())) ?? []
        tags = ((try? context.fetch(FetchDescriptor<PilotTag>())) ?? []).sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
        projects = ((try? context.fetch(FetchDescriptor<Project>())) ?? []).sorted { $0.createdAt < $1.createdAt }
        let list = (try? context.fetch(FetchDescriptor<ConversationMeta>())) ?? []
        metas = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Updates or creates ConversationMeta for a thread so Set Aside, Completed, and Reminders sync with macOS.
    func updateMeta(for key: String, title: String = "", from: String = "", _ mutate: (ConversationMeta) -> Void) {
        let m: ConversationMeta
        if let existing = metas[key] {
            m = existing
        } else {
            m = ConversationMeta(key: key)
            context.insert(m)
            metas[key] = m
        }
        if !title.isEmpty { m.cachedTitle = title }
        if !from.isEmpty { m.cachedFrom = from }
        mutate(m)
        save()
    }

    func save() {
        try? context.save()
        reload()
    }

    // MARK: Lists

    var live: [TodoItem] { todos.filter(\.isLive) }

    var needsNewDate: [TodoItem] { live.filter(\.phoneNeedsNewDate).sorted { ($0.dueDate ?? .distantPast) < ($1.dueDate ?? .distantPast) } }

    /// Due today: not done first (by time), then the ones you've done.
    var today: [TodoItem] {
        let cal = Calendar.current
        return live.filter { t in t.dueDate.map { cal.isDateInToday($0) } ?? false }
            .sorted { a, b in a.done != b.done ? !a.done : (a.dueDate ?? .distantPast) < (b.dueDate ?? .distantPast) }
    }

    /// Done today, wherever they were due (so the Today screen shows what you've got through).
    var doneToday: [TodoItem] {
        live.filter { t in t.done && (t.doneAt.map { Calendar.current.isDateInToday($0) } ?? false) }
    }

    var upcoming: [TodoItem] {
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date()))!
        return live.filter { !$0.done && ($0.dueDate ?? .distantPast) >= tomorrow }.sorted { $0.dueDate! < $1.dueDate! }
    }

    var anytime: [TodoItem] {
        live.filter { !$0.done && $0.dueDate == nil }
            .sorted { a, b in a.priorityRaw != b.priorityRaw ? a.priorityRaw > b.priorityRaw : a.createdAt > b.createdAt }
    }

    /// Done, still showing crossed out until you clear them (the same as the Mac).
    var completed: [TodoItem] {
        live.filter(\.done).sorted { ($0.doneAt ?? .distantPast) > ($1.doneAt ?? .distantPast) }
    }

    func project(_ id: String?) -> Project? { id.flatMap { pid in projects.first { $0.id == pid } } }
    func tag(_ id: String) -> PilotTag? { tags.first { $0.id == id } }
    var openProjects: [Project] { projects.filter { !$0.archived } }

    // MARK: Changes

    @discardableResult
    func add(_ form: TodoForm) -> TodoItem {
        let t = TodoItem(title: form.title)
        form.apply(to: t)
        context.insert(t)
        save()
        schedule(t)
        return t
    }

    func update(_ t: TodoItem, with form: TodoForm, recordUndo: Bool = true) {
        let snap = recordUndo ? TodoDTO(t) : nil
        form.apply(to: t)
        save()
        schedule(t)
        if let snap {
            UndoHistory.shared.record("Edited “\(t.title)”") { [weak self] in
                snap.apply(to: t)
                self?.save()
                self?.schedule(t)
                return true
            }
        }
    }

    /// (4.3) A new tag, or the one you already have with that name. It syncs to your Mac like any change.
    @discardableResult
    func createTag(_ name: String) -> PilotTag {
        if let existing = tags.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return existing }
        let t = PilotTag(name: name, colorHex: pilotPalette[(tags.count + 3) % pilotPalette.count])
        context.insert(t)
        save()
        return t
    }

    func toggleDone(_ t: TodoItem, recordUndo: Bool = true) {
        let snap = recordUndo ? TodoDTO(t) : nil
        t.done.toggle()
        t.doneAt = t.done ? Date() : nil
        if t.done { spawnNextRepeat(of: t) }
        save()
        schedule(t)
        if let snap {
            let label = t.done ? "Completed “\(t.title)”" : "Reopened “\(t.title)”"
            UndoHistory.shared.record(label) { [weak self] in
                snap.apply(to: t)
                self?.save()
                self?.schedule(t)
                return true
            }
        }
    }

    func toggleStep(_ t: TodoItem, _ id: String) {
        var s = t.phoneSteps
        guard let i = s.firstIndex(where: { $0.id == id }) else { return }
        s[i].done.toggle()
        t.phoneSteps = s
        save()
    }

    /// Moves a to-do's date, keeping its time of day.
    func move(_ t: TodoItem, toDaysFromNow days: Int) {
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: Date()))!
        let time = t.dueDate.map { cal.dateComponents([.hour, .minute], from: $0) } ?? DateComponents(hour: 17, minute: 0)
        t.dueDate = cal.date(bySettingHour: time.hour ?? 17, minute: time.minute ?? 0, second: 0, of: day)
        save()
        schedule(t)
    }

    /// To Recently Deleted on your Mac, where it can be restored.
    func delete(_ t: TodoItem, recordUndo: Bool = true) {
        let snap = recordUndo ? TodoDTO(t) : nil
        t.deletedAt = Date()
        save()
        schedule(t)
        if let snap {
            UndoHistory.shared.record("Deleted “\(t.title)”") { [weak self] in
                snap.apply(to: t)
                self?.save()
                self?.schedule(t)
                return true
            }
        }
    }

    /// Done ones move to the Completed list on your Mac.
    func clearCompleted() {
        let now = Date()
        for t in completed { t.clearedAt = now }
        save()
    }

    /// When a repeating to-do is ticked off, the next one appears with its new date (the same rule as the Mac).
    private func spawnNextRepeat(of t: TodoItem) {
        guard t.done, let rule = t.phoneRepeatRule else { return }
        if let id = t.nextRepeatID, let existing = todos.first(where: { $0.id == id }), existing.isLive { return }
        let cal = Calendar.current
        let base = rule.fromLastDone ? Date() : (t.dueDate ?? Date())
        guard let nextDay = rule.next(after: max(cal.startOfDay(for: base), cal.startOfDay(for: Date()).addingTimeInterval(-1)),
                                      lastDone: Date()) else { return }
        let time = t.dueDate.map { cal.dateComponents([.hour, .minute], from: $0) } ?? DateComponents(hour: 17, minute: 0)
        let next = TodoItem(title: t.title)
        next.notes = t.notes
        next.priority = t.priority
        next.dueDate = cal.date(bySettingHour: time.hour ?? 17, minute: time.minute ?? 0, second: 0, of: nextDay)
        next.tagIDs = t.tagIDs
        next.projectID = t.projectID
        next.phoneRepeatRule = rule
        next.phoneSteps = t.phoneSteps.map { var s = $0; s.done = false; return s }
        context.insert(next)
        t.nextRepeatID = next.id
        schedule(next)
    }

    // MARK: Reminders on the iPhone

    var alertsOn: Bool { UserDefaults.standard.object(forKey: Self.alertsKey) as? Bool ?? true }

    func schedule(_ t: TodoItem) {
        let center = UNUserNotificationCenter.current()
        let ids = ["todo-remind|\(t.id)", "todo-due|\(t.id)"]
        center.removePendingNotificationRequests(withIdentifiers: ids)
        guard alertsOn, t.isLive, !t.done else { return }
        let plan: [(String, Date?, String)] = [(ids[0], t.remindAt, "To-do reminder"), (ids[1], t.dueDate, "Due now")]
        for (id, when, title) in plan {
            guard let when, when > Date() else { continue }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = t.title
            content.sound = .default
            content.interruptionLevel = .timeSensitive     // (4.4) you asked to be told at this time: can come through a Focus
            content.threadIdentifier = "todos"
            content.categoryIdentifier = PhoneNotificationRouter.todoCategoryID
            content.userInfo = ["kind": "todo", "id": t.id]
            let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: when)   // (8.6) to the second
            center.add(UNNotificationRequest(identifier: id, content: content,
                                             trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false)))
        }
    }

    /// Sets every reminder again (after sync brings changes, or when you turn reminders on or off).
    func rescheduleAll() {
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let old = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix("todo-") }
            center.removePendingNotificationRequests(withIdentifiers: old)
            for t in live { schedule(t) }
        }
    }
}

// MARK: - The iPhone's half of sync

@MainActor @Observable
final class PhoneSync {
    static let shared = PhoneSync()
    @ObservationIgnored private let d = UserDefaults.standard

    var service: SyncService {
        didSet {
            d.set(service.rawValue, forKey: "syncService")
            connected = SyncAuth.shared.isConnected(service)
            accountName = nil; devices = []; problem = nil
            if connected { syncSoon(1); Task { await refreshAccountName() } }
        }
    }
    private(set) var connected: Bool
    private(set) var busy = false
    private(set) var lastSync: Date?
    private(set) var problem: String?
    private(set) var accountName: String?
    /// Your Macs (and any other iPhone), from their files.
    private(set) var devices: [(name: String, written: Date)] = []

    /// The iPhone carries to-dos, tags and projects, and (4.1) the settings: it keeps an exact copy of every
    /// setting record and only changes the ones you change here (Calm Mail, the Screener, VIPs…).
    private let kinds: [SyncKind] = [.todo, .tag, .project, .meta, .setting, .snooze]

    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var again = false
    @ObservationIgnored private var quietUntil = Date.distantPast
    @ObservationIgnored private var observer: NSObjectProtocol?

    private init() {
        let s = SyncService(rawValue: UserDefaults.standard.string(forKey: "syncService") ?? "") ?? .off
        service = s
        connected = SyncAuth.shared.isConnected(s)
    }

    // MARK: This iPhone

    private static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "syncDeviceID") { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: "syncDeviceID")
        return id
    }
    /// Named "mac-…" so your Macs read it like any other device's file.
    private var fileName: String { "mac-\(Self.deviceID).json" }

    private static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Sync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var ledgerURL: URL { folder.appendingPathComponent("ledger.json") }

    private static func loadLedger() -> SyncLedger {
        (try? Data(contentsOf: ledgerURL)).flatMap { try? JSONDecoder().decode(SyncLedger.self, from: $0) } ?? SyncLedger()
    }
    private static func saveLedger(_ l: SyncLedger) {
        if let data = try? JSONEncoder().encode(l) { try? data.write(to: ledgerURL, options: .atomic) }
    }

    private func cacheFolder(_ s: SyncService) -> URL {
        let dir = Self.folder.appendingPathComponent("from-\(s.rawValue)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func loadTags(_ s: SyncService) -> [String: String] {
        (try? Data(contentsOf: cacheFolder(s).appendingPathComponent("tags.json")))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }
    private func saveTags(_ t: [String: String], _ s: SyncService) {
        if let data = try? JSONEncoder().encode(t) { try? data.write(to: cacheFolder(s).appendingPathComponent("tags.json"), options: .atomic) }
    }

    // MARK: When to sync

    func start() {
        guard loop == nil else { return }
        observer = NotificationCenter.default.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { _ in
            Task { @MainActor in
                let s = PhoneSync.shared
                if Date() > s.quietUntil { s.syncSoon(15) }        // not our own saves while bringing changes in
            }
        }
        loop = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(120), tolerance: .seconds(15))
                PhoneSync.shared.syncSoon(0)
            }
        }
    }

    /// When you come back to Pilot Mail.
    func cameBack() {
        if (lastSync ?? .distantPast) < Date().addingTimeInterval(-30) { syncSoon(1) }
    }

    /// When you leave: send what's changed now, with a little extra time from iOS.
    func leaving() {
        guard service != .off, connected else { return }
        soon?.cancel()
        let ticket = BackgroundTicket()               // (in PhoneModel.swift)
        ticket.id = UIApplication.shared.beginBackgroundTask(withName: "Sync") { MainActor.assumeIsolated { ticket.end() } }
        Task { @MainActor in
            await syncNow()
            ticket.end()
        }
    }

    func syncSoon(_ seconds: Double) {
        guard service != .off, connected else { return }
        soon?.cancel()
        soon = Task { @MainActor in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(max(1, seconds * 0.1))) }
            guard !Task.isCancelled else { return }
            Task { @MainActor in await PhoneSync.shared.syncNow() }
        }
    }

    func syncNow() async {
        guard service != .off, connected else { return }
        if busy { again = true; return }
        busy = true
        repeat {
            again = false
            do {
                try await runOnce()
                problem = nil
                lastSync = Date()
            } catch {
                if !Self.isCancel(error) { problem = describe(error) }
            }
        } while again
        busy = false
    }

    // MARK: One sync (the same steps as the Mac's SyncEngine)

    private func runOnce() async throws {
        let svc = service
        let cloud: any SyncCloud = svc == .google ? GoogleDriveSync() : DropboxSync()
        let store = PhoneTodos.shared
        let context = store.context

        // 1. The other devices' files (downloading only the ones that changed).
        let files = try await cloud.list()
        let mine = files.first { $0.name == fileName }
        let others = files.filter { $0.name.hasPrefix("mac-") && $0.name.hasSuffix(".json") && $0.name != fileName }
        var tags = loadTags(svc)
        var remote: [SyncFile] = []
        var seen: [(name: String, written: Date)] = []
        for f in others {
            let cached = cacheFolder(svc).appendingPathComponent(f.name)
            var data: Data? = tags[f.name] == f.tag ? (try? Data(contentsOf: cached)) : nil
            if data == nil {
                let fresh = try await cloud.download(f)
                try? fresh.write(to: cached, options: .atomic)
                tags[f.name] = f.tag
                data = fresh
            }
            if let data, let file = try? JSONDecoder().decode(SyncFile.self, from: data) {
                remote.append(file)
                seen.append((file.name, SyncTime.date(file.written)))
            }
        }
        saveTags(tags.filter { k, _ in others.contains { $0.name == k } }, svc)
        guard svc == service else { return }
        devices = seen.sorted { $0.written > $1.written }

        // 2. What's changed on this iPhone since last time.
        let firstTime = !FileManager.default.fileExists(atPath: Self.ledgerURL.path)
        let joining = firstTime && !remote.isEmpty
        var ledger = Self.loadLedger()
        let now = SyncTime.now
        var local = PhoneLocalState(context: context)
        // (4.1) Safety: if the iPhone's copy of the settings couldn't be saved, leave settings alone this time.
        // And if it's empty but sync remembers having them, bring them all back rather than "deleting" them.
        let kinds = PhoneCalm.shared.unreadable ? self.kinds.filter { $0 != .setting } : self.kinds
        if (local.records[.setting] ?? [:]).isEmpty,
           (ledger.entries[SyncKind.setting.rawValue] ?? [:]).values.contains(where: { !$0.h.isEmpty }) {
            ledger.entries[SyncKind.setting.rawValue] = [:]
        }
        for kind in kinds {
            var entries = ledger.entries[kind.rawValue] ?? [:]
            let here = local.records[kind] ?? [:]
            for (id, r) in here where entries[id]?.h != r.h {
                entries[id] = SyncLedgerEntry(h: r.h, s: joining ? 0 : max(now, (entries[id]?.s ?? 0) + 1))
            }
            for (id, e) in entries where !e.h.isEmpty && here[id] == nil {
                entries[id] = SyncLedgerEntry(h: "", s: max(now, e.s + 1))
            }
            ledger.entries[kind.rawValue] = entries
        }

        // 3. Merge: for each item, the newest change wins.
        var merged: [String: [String: SyncRecord]] = [:]
        var changes: [SyncKind: [String: SyncRecord]] = [:]
        for kind in kinds {
            let here = local.records[kind] ?? [:]
            var m: [String: SyncRecord] = [:]
            for (id, e) in ledger.entries[kind.rawValue] ?? [:] {
                m[id] = SyncRecord(s: e.s, h: e.h, d: e.h.isEmpty ? nil : here[id]?.d)
            }
            for file in remote {
                for (id, r) in file.records[kind.rawValue] ?? [:] {
                    if let cur = m[id], !(r.s > cur.s || (r.s == cur.s && r.h > cur.h)) { continue }
                    m[id] = r
                }
            }
            merged[kind.rawValue] = m
            var entries = ledger.entries[kind.rawValue] ?? [:]
            for (id, r) in m {
                let mineNow = entries[id]
                if r.h != (mineNow?.h ?? "") { changes[kind, default: [:]][id] = r }
                else if let e = mineNow, r.s > e.s { entries[id] = SyncLedgerEntry(h: e.h, s: r.s) }
            }
            ledger.entries[kind.rawValue] = entries
        }

        // 4. Bring the winners in.
        quietUntil = Date().addingTimeInterval(5)
        let brought = local.apply(changes, context: context)
        quietUntil = Date().addingTimeInterval(5)
        for (kind, recs) in changes {
            for (id, r) in recs where brought.contains("\(kind.rawValue)|\(id)") {
                ledger.entries[kind.rawValue, default: [:]][id] = SyncLedgerEntry(h: r.h, s: r.s)
            }
        }
        if !brought.isEmpty {
            store.reload()
            store.rescheduleAll()
        }

        // 5. Forget deletions older than a year.
        let cutoff = now - 365 * 24 * 3600 * 1000      // (8.6) deletions are remembered for a year, as on the Mac
        for k in Array(merged.keys) { merged[k] = merged[k]?.filter { !($0.value.h.isEmpty && $0.value.s < cutoff) } }
        for k in Array(ledger.entries.keys) { ledger.entries[k] = ledger.entries[k]?.filter { !($0.value.h.isEmpty && $0.value.s < cutoff) } }
        Self.saveLedger(ledger)

        // 6. Send this iPhone's file, if anything in it changed.
        let fingerprint = SyncCoding.hash(SyncCoding.text(merged) ?? "")
        if fingerprint != ledger.uploaded || mine == nil {
            let file = SyncFile(device: Self.deviceID, name: "iPhone", written: now, records: merged)
            try await cloud.upload(name: fileName, data: try JSONEncoder().encode(file), replacing: mine)
            ledger.uploaded = fingerprint
            Self.saveLedger(ledger)
        }
    }

    // MARK: Connecting

    func connectGoogle() async throws { try await SyncAuth.shared.connectGoogle(); afterConnect() }
    func connectDropbox() async throws { try await SyncAuth.shared.connectDropbox(); afterConnect() }

    private func afterConnect() {
        connected = true
        problem = nil
        Task { await refreshAccountName() }
        syncSoon(0)
    }

    func disconnect() {
        SyncAuth.shared.disconnect(service)
        connected = false
        accountName = nil
        devices = []
        problem = nil
    }

    func refreshAccountName() async {
        guard connected else { accountName = nil; return }
        accountName = service == .google ? await GoogleDriveSync.whoAmI() : await DropboxSync.whoAmI()
    }

    static func isCancel(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? AuthError, case .cancelled = e { return true }
        return (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
    }

    func describe(_ error: Error) -> String {
        if let e = error as? SyncCloudError, case .http(let code, let text) = e {
            if text.contains("missing_scope") {
                return "Your Dropbox app is missing a permission. In the Dropbox App Console → Permissions, tick files.metadata.read, files.content.read and files.content.write, click Submit, then Disconnect and connect again."
            }
            if text.contains("accessNotConfigured") || text.contains("has not been used") || text.contains("is disabled") {
                return "The Google Drive API isn't turned on for your Google Cloud project. It's the same switch your Mac needed."
            }
            if code == 401 { return "The connection has run out. Tap Disconnect, then connect again." }
        }
        if let e = error as? AuthError, case .http(let text) = e {
            if text.contains("redirect_uri") {
                return "Dropbox didn't recognise the return link. Check that pilotmail-dropbox://auth is in your Dropbox app's Redirect URIs."
            }
            return "Sign-in didn't finish: \(text.prefix(200))"
        }
        if (error as NSError).domain == NSURLErrorDomain {
            return "Couldn't reach \(service.title). It'll try again by itself when you have a connection."
        }
        return error.localizedDescription
    }
}

/// Everything on this iPhone, as sync records. (The Mac's LocalState, without the Mac-only parts.)
@MainActor
struct PhoneLocalState {
    var records: [SyncKind: [String: LocalRecord]] = [:]
    var todos: [String: TodoItem] = [:]
    var tags: [String: PilotTag] = [:]
    var projects: [String: Project] = [:]
    var metas: [String: ConversationMeta] = [:]

    private static func record<T: Encodable>(_ dto: T) -> LocalRecord? {
        SyncCoding.text(dto).map { LocalRecord(h: SyncCoding.hash($0), d: $0) }
    }

    init(context: ModelContext) {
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
        for s in PhoneSnooze.shared.snoozed {
            recs[.snooze, default: [:]][s.id] = Self.record(SnoozeDTO(s))
        }
        recs[.setting] = PhoneCalm.shared.localRecords        // (4.1)
        records = recs
    }

    /// Brings the other devices' changes in. Returns "kind|id" for each one it brought in.
    mutating func apply(_ changes: [SyncKind: [String: SyncRecord]], context: ModelContext) -> Set<String> {
        var done: Set<String> = []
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
        for (id, r) in changes[.meta] ?? [:] {
            if let text = r.d {
                guard let dto = SyncCoding.decode(MetaDTO.self, text) else { continue }
                let m: ConversationMeta
                if let existing = metas[id] { m = existing } else {
                    m = ConversationMeta(key: id); context.insert(m); metas[id] = m
                }
                dto.apply(to: m)
            } else if let m = metas[id] { context.delete(m); metas[id] = nil }
            done.insert("meta|\(id)")
        }
        for (id, r) in changes[.todo] ?? [:] {
            if let text = r.d {
                guard let dto = SyncCoding.decode(TodoDTO.self, text) else { continue }
                let t: TodoItem
                if let existing = todos[id] { t = existing } else {
                    t = TodoItem(title: dto.title); t.id = id; context.insert(t); todos[id] = t
                }
                dto.apply(to: t)
            } else if let t = todos[id] { context.delete(t); todos[id] = nil }
            done.insert("todo|\(id)")
        }
        if !done.isEmpty { try? context.save() }
        // (4.1) Settings from your Macs, plus cross-device Snooze.
        for id in PhoneCalm.shared.applyFromSync(changes[.setting] ?? [:]) { done.insert("setting|\(id)") }
        for id in PhoneSnooze.shared.applyFromSync(changes[.snooze] ?? [:]) { done.insert("snooze|\(id)") }
        return done
    }
}
