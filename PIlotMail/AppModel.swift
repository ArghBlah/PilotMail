import Foundation
import SwiftUI
import AppKit
import SwiftData
import AuthenticationServices

enum AppMode: Hashable { case mail, todos, calendar, routines }
enum MailFilter: String, CaseIterable, Identifiable {
    case inbox = "Inbox", today = "Today", notes = "Notes", setAside = "Set Aside", upcoming = "Upcoming",
         waiting = "Waiting On", newsletters = "Newsletters", receipts = "Receipts",    // (7.2) receipts
         screener = "Screener"                                                           // (7.5) only shown while it's on
    var id: String { rawValue }
}
enum MailSort: String, CaseIterable, Identifiable {
    case newest = "Newest first", oldest = "Oldest first", sender = "Sender", subject = "Subject", unreadFirst = "Unread first"
    var id: String { rawValue }
}

struct ConversationSection: Identifiable {
    var id: String { newsletterSender ?? screenerSender.map { "screener|" + $0 } ?? title }
    let title: String
    let items: [Conversation]
    var newsletterSender: String? = nil   // set on the Newsletters tab: whose mail this section holds
    var screenerSender: String? = nil     // (7.5) set on the Screener tab: the new sender waiting for a yes or no
}

/// Thin coordinator owning focused services (`CalendarStore`, `SearchStore`, `TodoStore`) and mail account connections.
/// Mail loading lives in `AppModel+MailLoading.swift`, conversation building in `AppModel+Conversations.swift`,
/// and user actions in `AppModel+Actions.swift`.
@MainActor
@Observable
final class AppModel {
    /// The one shared copy, so the main window, quick capture and Shortcuts all see the same data.
    static let shared = AppModel()
    private var started = false

    // MARK: - Focused Services

    let calendar = CalendarStore()
    let search = SearchStore()
    let todoStore = TodoStore()

    // MARK: - Accounts

    var accounts: [Account] = [] { didSet { saveAccounts() } }

    // MARK: - Mail State

    var inboxThreads: [MailThread] = [] { didSet { recomputeTwins() } }
    var reminderThreads: [MailThread] = [] { didSet { recomputeTwins() } }
    var setAsideThreads: [MailThread] = [] { didSet { recomputeTwins() } }
    /// The same email in two of your accounts: kept copy's ID → the other copies' IDs.
    var twinsOf: [String: [String]] = [:]
    /// The copies left out of lists because another account has the same email: copy → the kept one.
    var hiddenTwins: [String: String] = [:]
    var sentThreads: [MailThread] = []                 // recent Sent conversations, for Waiting On
    var inboxLimit = Config.inboxPageSize
    /// The most "Load more" goes up to for one list (Gmail sends at most 500 at a time).
    static let maxListSize = 500
    var folderLimit = 100
    /// Accounts whose inbox filled the whole limit (so there may be older ones to load).
    var inboxFull: Set<String> = []
    var folderFull = false
    var isLoadingMore = false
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

    // MARK: - Search Façade (delegates to SearchStore)

    var searchResults: [MailThread]? {
        get { search.searchResults }
        set { search.searchResults = newValue }
    }
    var searchProblem: String? {
        get { search.searchProblem }
        set { search.searchProblem = newValue }
    }
    var searchText: String {
        get { search.searchText }
        set { search.searchText = newValue }
    }
    var quietSearchText: Bool {
        get { search.quietSearchText }
        set { search.quietSearchText = newValue }
    }
    var highlightTerms: [String] {
        get { search.highlightTerms }
        set { search.highlightTerms = newValue }
    }
    var isSearching: Bool {
        get { search.isSearching }
        set { search.isSearching = newValue }
    }

    func runSearch() async {
        let services = includedAccounts.compactMap { a in mail(a.email).map { (a.email, $0) } }
        await search.runSearch(services: services) { [weak self] msg in self?.errorMessage = msg }
    }

    func runSaved(_ s: SavedSearch) async {
        let services = includedAccounts.compactMap { a in mail(a.email).map { (a.email, $0) } }
        await search.runSaved(s, services: services) { [weak self] msg in self?.errorMessage = msg }
    }

    func clearSearch() { search.clearSearch() }

    // MARK: - Calendar Façade (delegates to CalendarStore)

    var events: [CalEvent] {
        get { calendar.events }
        set { calendar.events = newValue }
    }
    var eventsVersion: Int { calendar.eventsVersion }
    var calendars: [String: [CalListEntry]] {
        get { calendar.calendars }
        set { calendar.calendars = newValue }
    }
    var hiddenCalendars: Set<String> {
        get { calendar.hiddenCalendars }
        set { calendar.hiddenCalendars = newValue }
    }
    var cascadeMonths: Int {
        get { calendar.cascadeMonths }
        set { calendar.cascadeMonths = newValue }
    }
    var completedEvents: [String: CompletedEvent] {
        get { calendar.completedEvents }
        set { calendar.completedEvents = newValue }
    }
    var useAppleCalendar: Bool {
        get { calendar.useAppleCalendar }
        set { calendar.useAppleCalendar = newValue }
    }
    var appleCalendars: [AppleCalendarInfo] {
        get { calendar.appleCalendars }
        set { calendar.appleCalendars = newValue }
    }
    var appleCalendarStatus: String {
        get { calendar.appleCalendarStatus }
        set { calendar.appleCalendarStatus = newValue }
    }

    func loadAppleEvents(from: Date, to: Date) async -> [CalEvent] {
        await calendar.loadAppleEvents(from: from, to: to)
    }

    // MARK: - Organizing Layer & To-dos Façade (delegates to TodoStore)

    var metas: [String: ConversationMeta] = [:]
    var groups: [MergeGroup] = []

    var todos: [TodoItem] {
        get { todoStore.todos }
        set { todoStore.todos = newValue }
    }
    var blockRequest: BlockRequest? {
        get { todoStore.blockRequest }
        set { todoStore.blockRequest = newValue }
    }
    var tags: [PilotTag] {
        get { todoStore.tags }
        set { todoStore.tags = newValue }
    }
    var projects: [Project] {
        get { todoStore.projects }
        set { todoStore.projects = newValue }
    }
    var liveTodos: [TodoItem] { todoStore.liveTodos }

    func openTodos(for conversationKey: String) -> [TodoItem] {
        todoStore.openTodos(for: conversationKey, memberKeys: memberKeys(conversationKey))
    }

    func allTodos(for conversationKey: String) -> [TodoItem] {
        todoStore.allTodos(for: conversationKey, memberKeys: memberKeys(conversationKey))
    }

    // MARK: - UI & Connection State

    var isLoading = false
    var errorMessage: String? { didSet { ProblemLog.shared.note("Mail", errorMessage) } }
    var mode: AppMode = .mail
    /// Set this to jump to a conversation in the Mail view (e.g. from a to-do).
    var focusConversation: String?
    @ObservationIgnored var mailSelection: Set<String> = []
    var commandBarOpen = false
    var newTodoRequest = false
    var newEventRequest = false
    var showMailRequest = 0
    var pendingNewTodo: String?
    /// Set right after adding an account, to ask how much mail to download.
    var askDownloadFor: String?

    var clients: [String: GoogleClient] = [:]
    var imapServices: [String: IMAPService] = [:]
    var keepUnread: Set<String> = []
    var systemLabels: [String: [String: String]] = [:]
    var context: ModelContext?

    // Internal coordination state accessed by AppModel+MailLoading
    @ObservationIgnored var timer: Timer?
    @ObservationIgnored var fastTimer: Timer?
    @ObservationIgnored var tick = 0
    @ObservationIgnored var foldersLoadedAt: Date?
    @ObservationIgnored var wakingReminders = false
    @ObservationIgnored var cacheOrder: [String] = []
    let cacheLimit = 80
    @ObservationIgnored var inlineImages: [String: [String: Data]] = [:]
    @ObservationIgnored var inlineOrder: [String] = []
    @ObservationIgnored var gmailMarks: [String: String] = [:]
    @ObservationIgnored var refreshQueued = false
    @ObservationIgnored var checkQueued = false
    @ObservationIgnored private var serverCheck: Task<Void, Never>?

    // MARK: - Startup

    func start(context: ModelContext) {
        if let p = PilotStore.problem { ProblemLog.shared.note("Saved data", p) }
        prepareStorage(context)
        guard !started else { return }
        started = true
        if let data = UserDefaults.standard.data(forKey: "accounts"),
           let saved = try? JSONDecoder().decode([Account].self, from: data) {
            accounts = saved
        }
        for a in accounts {
            connect(a)
            if folders[a.email] == nil { folders[a.email] = defaultFolders(a.email) }
        }
        showLaunchSnapshot()
        Outgoing.shared.start(model: self)
        SnoozeManager.shared.start(model: self)
        Task { await refresh() }
        Task {
            try? await Task.sleep(for: .seconds(3), tolerance: .seconds(1))
            Notifier.requestPermission()
            try? await Task.sleep(for: .seconds(25), tolerance: .seconds(5))
            Task.detached(priority: .background) { MessageCache.prune(keepDownloads: true) }
            ContactBook.shared.harvest(self)
            Backup.shared.autoBackupIfDue(context: self.context)
            WeeklyReview.shared.scheduleReminder()
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
                await AppModel.shared.refresh(quiet: true)
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.saveLaunchSnapshot(waitUntilWritten: true) }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.tick += 1
                let woke = await self.wakeReminders()
                CalmMail.shared.tick(self)
                Task { await TravelPlanner.shared.update(self) }
                if woke || self.tick % 10 == 0 { await self.refresh(quiet: true) }
                else if self.tick % 2 == 0 { await self.checkMail(quiet: true) }
                else if !PowerState.shouldThrottle { await self.quickGmailCheck() }
            }
        }
        fastTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in if !PowerState.onBattery && !PowerState.shouldThrottle { await self?.quickGmailCheck() } }
        }
        fastTimer?.fireDate = Date().addingTimeInterval(30)
        timer?.tolerance = 5
        fastTimer?.tolerance = 5
    }

    private func saveAccounts() {
        if let data = try? JSONEncoder().encode(accounts) { UserDefaults.standard.set(data, forKey: "accounts") }
    }

    /// Opens your saved to-dos, tags and projects. Safe to call more than once.
    func prepareStorage(_ context: ModelContext? = nil) {
        guard self.context == nil else { return }
        self.context = context ?? PilotStore.container.mainContext
        loadLocal()
    }

    func loadLocal() {
        guard let context else { return }
        let m = (try? context.fetch(FetchDescriptor<ConversationMeta>())) ?? []
        metas = Dictionary(m.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        groups = (try? context.fetch(FetchDescriptor<MergeGroup>())) ?? []
        todoStore.load(from: context)
    }

    func save() {
        try? context?.save()
        PilotMapBridge.shared.notifyBridgeChanged()
    }

    // MARK: - Accounts

    func addAccount() async {
        do {
            let tokens = try await GoogleAuth.shared.signIn()
            let temp = GoogleClient(email: "", accessToken: tokens.access_token, expiresIn: tokens.expires_in)
            let email = try await GmailAPI(client: temp).profile().emailAddress
            if let refreshToken = tokens.refresh_token {
                if !Keychain.save(refreshToken, for: email) { ProblemLog.shared.note("Keychain", "Couldn't save the Google sign-in for \(email). You may have to sign in again next time.") }
            } else {
                ProblemLog.shared.note("Keychain", "Google didn't return a refresh token for \(email). You may have to sign in again next time.")
            }
            clients[email] = GoogleClient(email: email, accessToken: tokens.access_token, expiresIn: tokens.expires_in)
            if !accounts.contains(where: { $0.email == email }) {
                let color = pilotPalette[accounts.count % pilotPalette.count]
                accounts.append(Account(email: email, colorHex: color, includeInUnified: true))
                askDownloadFor = email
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
        Keychain.delete(IMAPSettings.keychainKey(email))
        clients[email] = nil
        imapServices[email] = nil
        IMAPWatcher.stop(email)
        try? FileManager.default.removeItem(at: IMAPService.previewsURL(for: email))
        folders[email] = nil
        labels[email] = nil
        systemLabels[email] = nil
        accounts.removeAll { $0.email == email }
        inboxThreads.removeAll { $0.account == email }
        reminderThreads.removeAll { $0.account == email }
        setAsideThreads.removeAll { $0.account == email }
        sentThreads.removeAll { $0.account == email }
        calendar.removeAccount(email)
        MailDownloader.shared.forget(email)
        MessageCache.removeAccount(email, keeping: accounts.map(\.email))
        for key in messageCache.keys where key.hasPrefix("\(email)|") { messageCache[key] = nil }
        gmailMarks[email] = nil
        saveLaunchSnapshot()
    }

    func account(_ email: String) -> Account? { accounts.first { $0.email == email } }
    func accountColor(_ email: String) -> Color { Color(hex: account(email)?.colorHex ?? "#6C757D") }
    var includedAccounts: [Account] { accounts.filter(\.includeInUnified) }

    private func connect(_ a: Account) {
        if let s = a.imap {
            imapServices[a.email] = IMAPService(email: a.email, settings: s)
            IMAPWatcher.start(email: a.email, settings: s) { [weak self] in
                Task { @MainActor [weak self] in self?.inboxChangedOnServer() }
            }
        } else {
            clients[a.email] = GoogleClient(email: a.email)
        }
    }

    func inboxChangedOnServer() {
        guard serverCheck == nil else { return }
        serverCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2), tolerance: .seconds(0.5))
            guard let self else { return }
            var waited = 0
            while (self.isCheckingMail || self.isLoading) && waited < 60 {
                try? await Task.sleep(for: .seconds(1), tolerance: .seconds(0.2))
                waited += 1
            }
            self.serverCheck = nil
            await self.checkMail(quiet: true)
        }
    }

    func mail(_ account: String) -> MailService? {
        if let s = imapServices[account] { return s }
        return clients[account].map { GmailAPI(client: $0) }
    }

    func mail(forKey threadKey: String) -> MailService? {
        mail(String(threadKey.split(separator: "|").first ?? ""))
    }

    @discardableResult
    func addIMAPAccount(email: String, settings: IMAPSettings, password: String) async throws -> String? {
        let email = email.trimmingCharacters(in: .whitespaces).lowercased()
        let password = password.trimmingCharacters(in: .whitespaces)
        try await IMAPService.test(email: email, settings: settings, password: password)
        if !Keychain.save(password, for: IMAPSettings.keychainKey(email)) { ProblemLog.shared.note("Keychain", "Couldn't save the password for \(email). You may have to enter it again next time.") }
        var isNew = false
        if let i = accounts.firstIndex(where: { $0.email == email }) {
            accounts[i].imap = settings
        } else {
            let color = pilotPalette[accounts.count % pilotPalette.count]
            accounts.append(Account(email: email, colorHex: color, includeInUnified: true, imap: settings))
            isNew = true
        }
        if let acc = account(email) { connect(acc) }
        Task { await refresh() }
        return isNew ? email : nil
    }
}
