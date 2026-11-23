import Foundation
import SwiftUI
import SwiftData
import AuthenticationServices

enum AppMode: Hashable { case mail, todos, calendar }
enum MailFilter: String, CaseIterable, Identifiable {
    case inbox = "Inbox", today = "Today", setAside = "Set Aside", upcoming = "Upcoming"
    var id: String { rawValue }
}
enum MailSort: String, CaseIterable, Identifiable {
    case newest = "Newest first", oldest = "Oldest first", sender = "Sender", subject = "Subject", unreadFirst = "Unread first"
    var id: String { rawValue }
}

struct ConversationSection: Identifiable {
    var id: String { title }
    let title: String
    let items: [Conversation]
}

@MainActor
@Observable
final class AppModel {
    /// The one shared copy, so the main window, quick capture and Shortcuts all see the same data.
    static let shared = AppModel()
    private var started = false

    // Accounts
    var accounts: [Account] = [] { didSet { saveAccounts() } }

    // Mail
    var inboxThreads: [MailThread] = []
    var reminderThreads: [MailThread] = []
    var setAsideThreads: [MailThread] = []
    var searchResults: [MailThread]?
    var searchText = ""
    var isSearching = false
    var messageCache: [String: [MailMessage]] = [:]   // keyed by "account|threadID"
    var labels: [String: [GLabel]] = [:]               // per account, for the Folder button
    var folders: [String: [MailFolder]] = [:]          // per account, for the sidebar
    var folderErrors: [String: String] = [:]           // per account, shown in the sidebar if labels can't load
    var currentFolder: MailFolder?                     // set while browsing a folder
    var folderThreads: [MailThread] = []
    var isLoadingFolder = false
    var isCheckingMail = false
    var isPrefetching = false
    var lastChecked: Date?
    var mailFilter: MailFilter = .inbox
    var mailSort: MailSort = .newest
    var unreadOnly = false
    var withTodosOnly = false
    var projectFilter: String?
    var tagFilter: String?

    // Calendar
    var events: [CalEvent] = []
    var calendars: [String: [CalListEntry]] = [:]
    var hiddenCalendars: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "hiddenCalendars") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenCalendars), forKey: "hiddenCalendars") }
    }
    var cascadeMonths: Int = max(1, UserDefaults.standard.integer(forKey: "cascadeMonths") == 0 ? 3 : UserDefaults.standard.integer(forKey: "cascadeMonths")) {
        didSet { UserDefaults.standard.set(cascadeMonths, forKey: "cascadeMonths") }
    }
    /// Calendar events you've ticked off (kept on this Mac).
    var completedEvents: [String: CompletedEvent] = {
        guard let data = UserDefaults.standard.data(forKey: "completedEvents"),
              let list = try? JSONDecoder().decode([CompletedEvent].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(Array(completedEvents.values)) {
                UserDefaults.standard.set(data, forKey: "completedEvents")
            }
        }
    }
    /// Show events from the calendars set up in Apple's Calendar app (iCloud, Exchange, etc.).
    var useAppleCalendar = UserDefaults.standard.bool(forKey: "useAppleCalendar") {
        didSet { UserDefaults.standard.set(useAppleCalendar, forKey: "useAppleCalendar") }
    }
    var appleCalendars: [AppleCalendarInfo] = []
    var appleCalendarStatus = ""

    // Your organizing layer (saved on this Mac)
    var metas: [String: ConversationMeta] = [:]
    var todos: [TodoItem] = []
    var tags: [PilotTag] = []
    var projects: [Project] = []
    var groups: [MergeGroup] = []

    // Status
    var isLoading = false
    var errorMessage: String?
    var mode: AppMode = .mail
    /// Set this to jump to a conversation in the Mail view (e.g. from a to-do).
    var focusConversation: String?
    /// Set right after adding an account, to ask how much mail to download.
    var askDownloadFor: String?

    var clients: [String: GoogleClient] = [:]
    var systemLabels: [String: [String: String]] = [:]   // account -> label name -> ID
    var context: ModelContext?
    private var timer: Timer?
    private var tick = 0

    // MARK: - Startup

    func start(context: ModelContext) {
        prepareStorage(context)
        guard !started else { return }
        started = true
        if let data = UserDefaults.standard.data(forKey: "accounts"),
           let saved = try? JSONDecoder().decode([Account].self, from: data) {
            accounts = saved
        }
        for a in accounts { clients[a.email] = GoogleClient(email: a.email) }
        Notifier.requestPermission()
        Task.detached(priority: .background) { MessageCache.prune(keepDownloads: true) }
        Outgoing.shared.start(model: self)
        Task { await refresh() }
        // Every minute: bring back due reminders. Every 2 minutes: check for new mail.
        // Every 10 minutes: full refresh (calendar, folders, reminder lists).
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.tick += 1
                let woke = await self.wakeReminders()
                if woke || self.tick % 10 == 0 { await self.refresh() }
                else if self.tick % 2 == 0 { await self.checkMail() }
            }
        }
    }

    private func saveAccounts() {
        if let data = try? JSONEncoder().encode(accounts) { UserDefaults.standard.set(data, forKey: "accounts") }
    }

    /// Opens your saved to-dos, tags and projects. Safe to call more than once.
    /// Quick capture and Shortcuts use this, since they can run before any window has opened.
    func prepareStorage(_ context: ModelContext? = nil) {
        guard self.context == nil else { return }
        self.context = context ?? PilotStore.container.mainContext
        loadLocal()
    }

    func loadLocal() {
        guard let context else { return }
        let m = (try? context.fetch(FetchDescriptor<ConversationMeta>())) ?? []
        metas = Dictionary(m.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        todos = (try? context.fetch(FetchDescriptor<TodoItem>())) ?? []
        tags = ((try? context.fetch(FetchDescriptor<PilotTag>())) ?? []).sorted { $0.name.lowercased() < $1.name.lowercased() }
        projects = ((try? context.fetch(FetchDescriptor<Project>())) ?? []).sorted { $0.name.lowercased() < $1.name.lowercased() }
        groups = (try? context.fetch(FetchDescriptor<MergeGroup>())) ?? []
    }

    func save() { try? context?.save() }

    // MARK: - Accounts

    func addAccount() async {
        do {
            let tokens = try await GoogleAuth.shared.signIn()
            let temp = GoogleClient(email: "", accessToken: tokens.access_token, expiresIn: tokens.expires_in)
            let email = try await GmailAPI(client: temp).profile().emailAddress
            Keychain.save(tokens.refresh_token!, for: email)
            clients[email] = GoogleClient(email: email, accessToken: tokens.access_token, expiresIn: tokens.expires_in)
            if !accounts.contains(where: { $0.email == email }) {
                let color = pilotPalette[accounts.count % pilotPalette.count]
                accounts.append(Account(email: email, colorHex: color, includeInUnified: true))
                askDownloadFor = email   // ask how much mail to keep on this Mac
            }
            await refresh()
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code != .canceledLogin {
                errorMessage = error.localizedDescription
            }
        }
    }

    func removeAccount(_ email: String) {
        Keychain.delete(email)
        clients[email] = nil
        accounts.removeAll { $0.email == email }
        inboxThreads.removeAll { $0.account == email }
        reminderThreads.removeAll { $0.account == email }
        setAsideThreads.removeAll { $0.account == email }
        events.removeAll { $0.account == email }
        calendars[email] = nil
    }

    func account(_ email: String) -> Account? { accounts.first { $0.email == email } }
    func accountColor(_ email: String) -> Color { Color(hex: account(email)?.colorHex ?? "#6C757D") }
    var includedAccounts: [Account] { accounts.filter(\.includeInUnified) }

    // MARK: - Loading from Google

    func refresh() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        await wakeReminders()

        var inbox: [MailThread] = [], waiting: [MailThread] = [], aside: [MailThread] = []
        var newEvents: [CalEvent] = []
        var problems: [String] = []
        let from = Calendar.current.startOfDay(for: Date())
        let to = Calendar.current.date(byAdding: .month, value: cascadeMonths, to: from)!

        for a in accounts {
            guard let c = clients[a.email] else { continue }
            let gmail = GmailAPI(client: c)
            // Folders load first and on their own, so a problem elsewhere can't leave the list empty.
            await loadFolders(a.email)
            do {
                let reminderID = try await systemLabel(Config.reminderLabelName, for: a.email)
                let asideID = try await systemLabel(Config.setAsideLabelName, for: a.email)
                inbox += try await gmail.threads(labelID: "INBOX")
                waiting += try await gmail.threads(labelID: reminderID, max: 100)
                aside += try await gmail.threads(labelID: asideID, max: 100)
            } catch {
                problems.append("\(a.email) mail: \(error.localizedDescription)")
            }
            do {
                let cal = CalendarAPI(client: c)
                let cals = try await cal.calendars()
                calendars[a.email] = cals
                for entry in cals where !hiddenCalendars.contains("\(a.email)|\(entry.id)") {
                    newEvents += (try? await cal.events(in: entry, from: from, to: to)) ?? []
                }
            } catch {
                problems.append("\(a.email) calendar: \(error.localizedDescription)")
            }
        }
        inboxThreads = inbox
        reminderThreads = waiting
        setAsideThreads = aside
        newEvents += await loadAppleEvents(from: from, to: to)
        events = newEvents.sorted { $0.start < $1.start }
        lastChecked = Date()
        errorMessage = problems.isEmpty ? nil : problems.joined(separator: "\n")
        if !searchText.isEmpty { await runSearch() }
        Task { await prefetchMessages() }
        if let f = currentFolder { await openFolder(f) }
    }

    /// Quick check for new mail: just the inboxes (and the open folder). Used by the Check Mail button.
    func checkMail() async {
        guard !isCheckingMail && !isLoading else { return }
        isCheckingMail = true
        defer { isCheckingMail = false }
        await wakeReminders()
        var inbox: [MailThread] = []
        var problems: [String] = []
        for a in accounts {
            guard let c = clients[a.email] else { continue }
            do { inbox += try await GmailAPI(client: c).threads(labelID: "INBOX") }
            catch { problems.append("\(a.email): \(error.localizedDescription)") }
        }
        // New messages in an open conversation should show up when it's reopened.
        let changed = Set(inbox.filter { new in
            !inboxThreads.contains { $0.id == new.id && $0.messageCount == new.messageCount }
        }.map(\.id))
        for key in changed { messageCache[key] = nil }
        if !changed.isEmpty { Task { await prefetchMessages() } }
        inboxThreads = inbox
        lastChecked = Date()
        if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
        if let f = currentFolder { await openFolder(f) }
    }

    // MARK: - Apple Calendar

    func loadAppleEvents(from: Date, to: Date) async -> [CalEvent] {
        guard useAppleCalendar else { appleCalendars = []; return [] }
        guard await AppleCalendar.requestAccess() else {
            appleCalendarStatus = AppleCalendar.statusText
            return []
        }
        appleCalendarStatus = AppleCalendar.statusText
        AppleCalendar.hideGoogleDuplicatesOnce(&hiddenCalendars)
        appleCalendars = AppleCalendar.calendars()
        return AppleCalendar.events(from: from, to: to, hidden: hiddenCalendars)
    }

    // MARK: - Folders

    /// Gmail's built-in folders are always listed; your labels are added when they load.
    func loadFolders(_ email: String) async {
        if folders[email] == nil { folders[email] = MailFolder.system(for: email) }
        guard let c = clients[email] else { folderErrors[email] = "Not signed in"; return }
        do {
            let allLabels = try await GmailAPI(client: c).labels()
            labels[email] = allLabels
                .filter { $0.isUserLabel && !$0.name.hasPrefix("Pilot/") }
                .sorted { $0.name.lowercased() < $1.name.lowercased() }
            folders[email] = MailFolder.system(for: email) + MailFolder.user(allLabels, account: email)
            folderErrors[email] = nil
        } catch {
            folderErrors[email] = error.localizedDescription
        }
    }
    /// Shows a Gmail folder/label (Inbox, Sent, Trash, your labels…) in the mail list.
    func openFolder(_ folder: MailFolder) async {
        if currentFolder?.id != folder.id { folderThreads = [] }
        currentFolder = folder
        searchResults = nil
        guard let c = clients[folder.account] else { return }
        isLoadingFolder = true
        defer { isLoadingFolder = false }
        do {
            let threads = try await GmailAPI(client: c).threads(labelID: folder.labelID, max: 100)
            if currentFolder?.id == folder.id { folderThreads = threads }
        } catch { errorMessage = "\(folder.path): \(error.localizedDescription)" }
    }

    func closeFolder() {
        currentFolder = nil
        folderThreads = []
    }

    /// The ID of one of the app's own Gmail labels, creating it the first time.
    func systemLabel(_ name: String, for email: String) async throws -> String {
        if let id = systemLabels[email]?[name] { return id }
        guard let c = clients[email] else { throw APIError.notSignedIn(email) }
        let id = try await GmailAPI(client: c).labelID(named: name)
        systemLabels[email, default: [:]][name] = id
        return id
    }

    func client(for threadKey: String) -> GoogleClient? {
        clients[String(threadKey.split(separator: "|").first ?? "")]
    }

    // MARK: - Search

    /// Runs a Boolean search across every included account in Gmail.
    func runSearch() async {
        let text = searchText.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let expr = SearchExpr.parse(text) else { searchResults = nil; return }
        isSearching = true
        defer { isSearching = false }
        var out: [MailThread] = []
        for a in includedAccounts {
            guard let c = clients[a.email] else { continue }
            do { out += try await GmailAPI(client: c).threads(query: expr.gmail, max: 50) }
            catch { errorMessage = "Search in \(a.email): \(error.localizedDescription)" }
        }
        searchResults = out.sorted { $0.date > $1.date }
    }

    func clearSearch() {
        searchText = ""
        searchResults = nil
    }

    // MARK: - Building conversations

    /// Which merge group (if any) a thread belongs to.
    func groupKey(for threadKey: String) -> String? {
        groups.first { $0.memberKeys.contains(threadKey) }?.id
    }

    func memberKeys(_ conversationKey: String) -> [String] {
        if let g = groups.first(where: { $0.id == conversationKey }) { return g.memberKeys }
        return [conversationKey]
    }

    /// Turns Gmail threads into conversations, combining merged ones.
    func conversations(from threads: [MailThread]) -> [Conversation] {
        var byKey: [String: [MailThread]] = [:]
        var order: [String] = []
        for t in threads {
            let key = groupKey(for: t.id) ?? t.id
            if byKey[key] == nil { order.append(key) }
            if !(byKey[key]?.contains(where: { $0.id == t.id }) ?? false) { byKey[key, default: []].append(t) }
        }
        return order.map { key in
            let ts = byKey[key]!
            let title = groups.first { $0.id == key }?.title ?? ts.max { $0.date < $1.date }!.subject
            return Conversation(id: key, threads: ts, title: title)
        }
    }

    /// To-dos still on your lists (done ones included, crossed out, until you clear them).
    var liveTodos: [TodoItem] { todos.filter(\.isLive) }

    func openTodos(for conversationKey: String) -> [TodoItem] {
        let keys = Set(memberKeys(conversationKey) + [conversationKey])
        return liveTodos.filter { !$0.done && keys.contains($0.conversationKey ?? "") }
    }

    func allTodos(for conversationKey: String) -> [TodoItem] {
        let keys = Set(memberKeys(conversationKey) + [conversationKey])
        return liveTodos.filter { keys.contains($0.conversationKey ?? "") }
            .sorted { ($0.done ? 1 : 0, $0.createdAt) < ($1.done ? 1 : 0, $1.createdAt) }
    }

    /// The list for the current tab (Inbox / Today / Set Aside / Upcoming), in sections.
    func mailSections(_ tab: MailFilter? = nil) -> [ConversationSection] {
        if tab == nil, let f = currentFolder {
            let title = "\(f.path) · \(f.account)"
            return [ConversationSection(title: title, items: applyFilters(conversations(from: folderThreads)))]
        }
        if tab == nil, let results = searchResults {
            return [ConversationSection(title: "\(results.count) search results", items: applyFilters(conversations(from: results)))]
        }
        let included = Set(includedAccounts.map(\.email))
        let inbox = conversations(from: inboxThreads.filter { included.contains($0.account) })
            .filter { !(metas[$0.id]?.isWaiting ?? false) && !(metas[$0.id]?.setAside ?? false) }
        let cal = Calendar.current

        switch tab ?? mailFilter {
        case .inbox:
            return [ConversationSection(title: "Inbox", items: applyFilters(inbox))]

        case .today:
            let pool = conversations(from: (inboxThreads + reminderThreads + setAsideThreads).filter { included.contains($0.account) })
            let dueToday = pool.filter { c in
                openTodos(for: c.id).contains { ($0.dueDate.map { cal.isDateInToday($0) || $0 < Date() } ?? false) }
            }
            let backLater = pool.filter { c in
                guard let r = metas[c.id]?.remindAt else { return false }
                return r > Date() && cal.isDateInToday(r)
            }
            let arrived = inbox.filter { cal.isDateInToday($0.date) }
            return [
                ConversationSection(title: "To-dos due today", items: applyFilters(dueToday)),
                ConversationSection(title: "Coming back later today", items: applyFilters(backLater)),
                ConversationSection(title: "Arrived today", items: applyFilters(arrived))
            ].filter { !$0.items.isEmpty }

        case .setAside:
            let aside = conversations(from: setAsideThreads.filter { included.contains($0.account) })
            return [ConversationSection(title: "Set aside", items: applyFilters(aside))]

        case .upcoming:
            let waiting = conversations(from: reminderThreads.filter { included.contains($0.account) })
                .sorted { (metas[$0.id]?.remindAt ?? .distantFuture) < (metas[$1.id]?.remindAt ?? .distantFuture) }
            var buckets: [String: [Conversation]] = [:]
            var order: [String] = []
            for c in waiting {
                let title = dayTitle(metas[c.id]?.remindAt)
                if buckets[title] == nil { order.append(title) }
                buckets[title, default: []].append(c)
            }
            return order.map { ConversationSection(title: $0, items: applyFilters(buckets[$0]!, keepOrder: true)) }
        }
    }

    private func applyFilters(_ list: [Conversation], keepOrder: Bool = false) -> [Conversation] {
        var out = list
        if unreadOnly { out = out.filter(\.unread) }
        if withTodosOnly { out = out.filter { !openTodos(for: $0.id).isEmpty } }
        if let p = projectFilter { out = out.filter { metas[$0.id]?.projectID == p } }
        if let t = tagFilter { out = out.filter { metas[$0.id]?.tagIDs.contains(t) ?? false } }
        if keepOrder { return out }
        switch mailSort {
        case .newest: return out.sorted { $0.date > $1.date }
        case .oldest: return out.sorted { $0.date < $1.date }
        case .sender: return out.sorted { $0.from.lowercased() < $1.from.lowercased() }
        case .subject: return out.sorted { $0.title.lowercased() < $1.title.lowercased() }
        case .unreadFirst: return out.sorted { ($0.unread ? 0 : 1, $1.date) < ($1.unread ? 0 : 1, $0.date) }
        }
    }

    func dayTitle(_ date: Date?) -> String {
        guard let date else { return "No date" }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInTomorrow(date) { return "Tomorrow" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: Date()), to: cal.startOfDay(for: date)).day ?? 0
        if days > 1 && days < 7 { return date.formatted(.dateTime.weekday(.wide)) }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    func count(_ filter: MailFilter) -> Int {
        mailSections(filter).reduce(0) { $0 + $1.items.count }
    }

    // MARK: - Opening a conversation

    /// Loads every message in a conversation (all merged threads), oldest first.
    /// Uses the copy saved on this Mac when it's up to date, so most emails open instantly.
    func loadMessages(_ conversation: Conversation) async -> [MailMessage] {
        var all: [MailMessage] = []
        // How many messages Gmail says each thread has right now.
        let expected = Dictionary(conversation.threads.map { ($0.id, $0.messageCount) }, uniquingKeysWith: { a, _ in a })
        for key in memberKeys(conversation.id) {
            if let msgs = cachedMessages(key, expectedCount: expected[key]) { all += msgs; continue }
            if let msgs = await downloadMessages(key) { all += msgs }
        }
        // Marking as read happens separately, only after the conversation has been on screen a while (see markReadAfterViewing).
        return all.sorted { $0.date < $1.date }
    }

    /// Marks a conversation as read, but only if it stays on screen for 5 seconds.
    /// If you click away sooner, the task is cancelled and it stays unread.
    func markReadAfterViewing(_ conversation: Conversation) async {
        let unread = conversation.threads.filter(\.unread)
        guard !unread.isEmpty else { return }
        try? await Task.sleep(for: .seconds(5))
        guard !Task.isCancelled else { return }
        setUnreadLocally(conversation, unread: false)
        for t in unread {
            if let c = clients[t.account] { try? await GmailAPI(client: c).modify(t.threadID, remove: ["UNREAD"]) }
        }
    }

    /// The saved copy, if it has the same number of messages Gmail reports (nil = needs downloading).
    private func cachedMessages(_ key: String, expectedCount: Int?) -> [MailMessage]? {
        if let mem = messageCache[key], expectedCount == nil || mem.count == expectedCount { return mem }
        if let disk = MessageCache.load(key), !disk.isEmpty, expectedCount == nil || disk.count == expectedCount {
            messageCache[key] = disk
            return disk
        }
        return nil
    }

    @discardableResult
    private func downloadMessages(_ key: String) async -> [MailMessage]? {
        guard let c = client(for: key) else { return nil }
        let threadID = String(key.split(separator: "|").last ?? "")
        do {
            let msgs = try await GmailAPI(client: c).messages(threadID: threadID)
            messageCache[key] = msgs
            MessageCache.save(key, msgs)
            return msgs
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    /// Quietly downloads the newest inbox conversations ahead of time, so they open instantly.
    func prefetchMessages() async {
        guard !isPrefetching else { return }
        isPrefetching = true
        defer { isPrefetching = false }
        let newest = inboxThreads.sorted { $0.date > $1.date }.prefix(30)
        for t in newest where cachedMessages(t.id, expectedCount: t.messageCount) == nil {
            await downloadMessages(t.id)
            try? await Task.sleep(for: .milliseconds(150))   // gentle on Gmail's rate limits
        }
    }

    func setUnreadLocally(_ conversation: Conversation, unread: Bool) {
        let ids = Set(conversation.threads.map(\.id))
        func fix(_ list: inout [MailThread]) {
            for i in list.indices where ids.contains(list[i].id) && list[i].unread != unread {
                let t = list[i]
                list[i] = MailThread(account: t.account, threadID: t.threadID, subject: t.subject, from: t.from,
                                     participants: t.participants, snippet: t.snippet, date: t.date, unread: unread,
                                     messageCount: t.messageCount, labelIDs: t.labelIDs)
            }
        }
        fix(&inboxThreads); fix(&reminderThreads); fix(&setAsideThreads); fix(&folderThreads)
        if var r = searchResults { fix(&r); searchResults = r }
    }

    /// Downloads inline images so they can be shown inside the email.
    func loadInlineImages(_ message: MailMessage) async -> [String: Data] {
        guard let c = clients[message.account] else { return [:] }
        var out: [String: Data] = [:]
        for (cid, info) in message.inline {
            if let d = try? await GmailAPI(client: c).attachment(messageID: info.messageID, attachmentID: info.attachmentID) {
                out[cid] = d
            }
        }
        return out
    }

    func downloadAttachment(_ a: AttachmentInfo, account: String) async -> Data? {
        guard let c = clients[account] else { return nil }
        do { return try await GmailAPI(client: c).attachment(messageID: a.messageID, attachmentID: a.attachmentID) }
        catch { errorMessage = error.localizedDescription; return nil }
    }
}
