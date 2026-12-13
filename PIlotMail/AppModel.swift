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

@MainActor
@Observable
final class AppModel {
    /// The one shared copy, so the main window, quick capture and Shortcuts all see the same data.
    static let shared = AppModel()
    private var started = false

    // Accounts
    var accounts: [Account] = [] { didSet { saveAccounts() } }

    // Mail
    var inboxThreads: [MailThread] = [] { didSet { recomputeTwins() } }
    var reminderThreads: [MailThread] = [] { didSet { recomputeTwins() } }
    var setAsideThreads: [MailThread] = [] { didSet { recomputeTwins() } }
    /// (9.3) The same email in two of your accounts: kept copy's ID → the other copies' IDs.
    private(set) var twinsOf: [String: [String]] = [:]
    /// (9.3) The copies left out of lists because another account has the same email: copy → the kept one.
    private(set) var hiddenTwins: [String: String] = [:]
    var sentThreads: [MailThread] = []                 // recent Sent conversations, for Waiting On
    var searchResults: [MailThread]?
    var searchProblem: String?                          // (8.6) why the last search couldn't be understood
    var searchText = ""
    /// While a saved search fills in the search box, the tips card stays away.
    @ObservationIgnored var quietSearchText = false
    // "Load more" (4.5): how many conversations each list asks for. They go back to the usual size at launch.
    var inboxLimit = Config.inboxPageSize
    /// The most "Load more" goes up to for one list (Gmail sends at most 500 at a time).
    static let maxListSize = 500
    var folderLimit = 100
    /// Accounts whose inbox filled the whole limit (so there may be older ones to load).
    var inboxFull: Set<String> = []
    var folderFull = false
    var isLoadingMore = false
    var highlightTerms: [String] = []                  // words from your search, highlighted in the emails found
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
    var events: [CalEvent] = [] { didSet { eventsVersion &+= 1 } }
    /// Goes up whenever `events` changes, so things worked out from the events can tell when to redo them.
    @ObservationIgnored private(set) var eventsVersion = 0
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
    /// "Block time on your calendar" waiting to be shown by the main window (see askToBlock).
    var blockRequest: BlockRequest?
    var tags: [PilotTag] = []
    var projects: [Project] = []
    var groups: [MergeGroup] = []

    // Status
    var isLoading = false
    var errorMessage: String? { didSet { ProblemLog.shared.note("Mail", errorMessage) } }      // (8.1) also kept in the problem log
    var mode: AppMode = .mail
    /// Set this to jump to a conversation in the Mail view (e.g. from a to-do).
    var focusConversation: String?
    @ObservationIgnored var mailSelection: Set<String> = []   // conversations open in Mail (for the command bar)
    var commandBarOpen = false        // while it's open, single-letter mail shortcuts are off
    var newTodoRequest = false        // the command bar asked the To-dos page to open its New to-do window
    var newEventRequest = false       // (7.7) ⌘N on the Calendar page: open a new event
    var showMailRequest = 0           // (7.7) go to Mail (Show All Emails from This Sender)
    var pendingNewTodo: String?                         // a conversation swiped "To-do": its view opens the new to-do window
    /// Set right after adding an account, to ask how much mail to download.
    var askDownloadFor: String?

    var clients: [String: GoogleClient] = [:]
    var imapServices: [String: IMAPService] = [:]        // iCloud and other IMAP accounts
    /// Conversations where you just marked a message unread, so the 5-second timer doesn't undo it.
    var keepUnread: Set<String> = []
    var systemLabels: [String: [String: String]] = [:]   // account -> label name -> ID
    var context: ModelContext?
    private var timer: Timer?
    @ObservationIgnored private var fastTimer: Timer?
    private var tick = 0
    @ObservationIgnored private var foldersLoadedAt: Date?
    @ObservationIgnored var wakingReminders = false       // so two checks never bring the same reminder back twice
    // Opened conversations kept in memory (the rest stay on disk), most recent last.
    @ObservationIgnored private var cacheOrder: [String] = []
    private let cacheLimit = 80
    // Inline pictures already downloaded, so reopening an email doesn't fetch them again.
    @ObservationIgnored private var inlineImages: [String: [String: Data]] = [:]
    @ObservationIgnored private var inlineOrder: [String] = []

    // MARK: - Startup

    func start(context: ModelContext) {
        if let p = PilotStore.problem { ProblemLog.shared.note("Saved data", p) }      // (8.1)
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
        // Launch happens in stages, most-used first:
        // 1. Right away: the inbox and calendar exactly as you last saw them (saved on this Mac).
        showLaunchSnapshot()
        Outgoing.shared.start(model: self)
        SnoozeManager.shared.start(model: self)
        // 2. Fresh inboxes and calendars, every account at once (see refresh).
        Task { await refresh() }
        // 3. Housekeeping that can wait until you're settled in.
        Task {
            try? await Task.sleep(for: .seconds(3), tolerance: .seconds(1))
            Notifier.requestPermission()
            try? await Task.sleep(for: .seconds(25), tolerance: .seconds(5))
            Task.detached(priority: .background) { MessageCache.prune(keepDownloads: true) }
            ContactBook.shared.harvest(self)
            Backup.shared.autoBackupIfDue(context: self.context)      // (8.1) once a week
            WeeklyReview.shared.scheduleReminder()                     // (8.1)
        }
        // After the Mac wakes, check straight away instead of waiting for the next timer.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))     // give Wi-Fi a moment to reconnect
                await AppModel.shared.refresh(quiet: true)
            }
        }
        // Save what's on screen when you quit, so the next launch opens on it.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { AppModel.shared.saveLaunchSnapshot(waitUntilWritten: true) }
        }
        // Every minute: bring back due reminders. Every 2 minutes: check for new mail.
        // Every 10 minutes: full refresh (calendar, folders, reminder lists).
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.tick += 1
                let woke = await self.wakeReminders()
                CalmMail.shared.tick(self)      // batched delivery happens here when a delivery time passes
                Task { await TravelPlanner.shared.update(self) }   // (6.2) when to leave
                if woke || self.tick % 10 == 0 { await self.refresh(quiet: true) }
                else if self.tick % 2 == 0 { await self.checkMail(quiet: true) }
                else if !PowerState.shouldThrottle { await self.quickGmailCheck() }      // (6.1) the odd minutes; throttled in Low Power Mode or <20% battery
            }
        }
        // (6.1) And at the half-minutes: Gmail every 30 seconds in all.
        fastTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            // (8.5) Only on the charger: on battery Gmail is checked once a minute, in Low Power Mode or <20% battery every 2.
            Task { @MainActor [weak self] in if !PowerState.onBattery && !PowerState.shouldThrottle { await self?.quickGmailCheck() } }
        }
        fastTimer?.fireDate = Date().addingTimeInterval(30)
        // (8.5) A few seconds of give, so macOS can wake the Mac once for several apps instead of once each.
        timer?.tolerance = 5
        fastTimer?.tolerance = 5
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
            if let refreshToken = tokens.refresh_token {
                if !Keychain.save(refreshToken, for: email) { ProblemLog.shared.note("Keychain", "Couldn't save the Google sign-in for \(email). You may have to sign in again next time.") }      // (8.3)
            } else {
                ProblemLog.shared.note("Keychain", "Google didn't return a refresh token for \(email). You may have to sign in again next time.")
            }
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
        Keychain.delete(IMAPSettings.keychainKey(email))
        clients[email] = nil
        imapServices[email] = nil
        IMAPWatcher.stop(email)                                                          // (6.0)
        try? FileManager.default.removeItem(at: IMAPService.previewsURL(for: email))      // (6.0) its preview lines
        folders[email] = nil
        labels[email] = nil
        systemLabels[email] = nil
        accounts.removeAll { $0.email == email }
        inboxThreads.removeAll { $0.account == email }
        reminderThreads.removeAll { $0.account == email }
        setAsideThreads.removeAll { $0.account == email }
        sentThreads.removeAll { $0.account == email }
        events.removeAll { $0.account == email }
        calendars[email] = nil
        // (8.6) Its download stops, and the mail saved on this Mac for it is deleted.
        MailDownloader.shared.forget(email)
        MessageCache.removeAccount(email, keeping: accounts.map(\.email))
        for key in messageCache.keys where key.hasPrefix("\(email)|") { messageCache[key] = nil }
        gmailMarks[email] = nil
        saveLaunchSnapshot()
    }

    func account(_ email: String) -> Account? { accounts.first { $0.email == email } }
    func accountColor(_ email: String) -> Color { Color(hex: account(email)?.colorHex ?? "#6C757D") }
    var includedAccounts: [Account] { accounts.filter(\.includeInUnified) }

    /// Sets up the connection for an account (Google sign-in, or IMAP server + Keychain password).
    private func connect(_ a: Account) {
        if let s = a.imap {
            imapServices[a.email] = IMAPService(email: a.email, settings: s)
            // (6.0) Instant new mail: the server says when something lands in the inbox.
            IMAPWatcher.start(email: a.email, settings: s) { [weak self] in
                Task { @MainActor [weak self] in self?.inboxChangedOnServer() }
            }
        }
        else { clients[a.email] = GoogleClient(email: a.email) }
    }

    @ObservationIgnored private var serverCheck: Task<Void, Never>?

    /// (6.0) An iCloud inbox changed (new mail, or mail moved away on another device): check now instead of at the
    /// next regular check. A burst of changes counts once, and a check already under way finishes first.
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

    /// Mail for an account, whichever kind it is.
    func mail(_ account: String) -> MailService? {
        if let s = imapServices[account] { return s }
        return clients[account].map { GmailAPI(client: $0) }
    }

    /// Mail for a thread key ("account|threadID").
    func mail(forKey threadKey: String) -> MailService? {
        mail(String(threadKey.split(separator: "|").first ?? ""))
    }

    /// Adds an iCloud (or other IMAP) account after checking the password works for both receiving and sending.
    /// Returns the address, or nil if it was already added (then only its settings are updated).
    @discardableResult
    func addIMAPAccount(email: String, settings: IMAPSettings, password: String) async throws -> String? {
        let email = email.trimmingCharacters(in: .whitespaces).lowercased()
        let password = password.trimmingCharacters(in: .whitespaces)
        try await IMAPService.test(email: email, settings: settings, password: password)
        if !Keychain.save(password, for: IMAPSettings.keychainKey(email)) { ProblemLog.shared.note("Keychain", "Couldn't save the password for \(email). You may have to enter it again next time.") }      // (8.3)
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

    // MARK: - Loading from Google

    /// Loads everything, most-used first:
    /// 1. Inboxes and calendars, every account at the same time. Each inbox shows the moment it arrives.
    /// 2. The Reminder and Set Aside lists (Upcoming, Set Aside and Today).
    /// 3. A little later, in the background: folders, Sent, routine spotting, then downloading the newest emails.
    /// An account that can't be reached keeps showing what it had, instead of going blank.
    /// `quiet`: an automatic refresh (the mail-check panel only shows if something goes wrong).
    func refresh(quiet: Bool = false) async {
        // (8.6) Asked while one is already running (say, just after adding an event): one more refresh runs
        // after it, so the change shows. Anyone waiting gets control back once that's done.
        if isLoading {
            guard !refreshQueued else { await waitWhile { self.isLoading }; return }
            refreshQueued = true
            await waitWhile { self.isLoading }
            refreshQueued = false
            guard !isLoading else { return }
        }
        isLoading = true
        defer { isLoading = false }
        // (4.8.4) A mail check already under way finishes first, so the inboxes aren't fetched twice at once.
        while isCheckingMail { try? await Task.sleep(for: .milliseconds(200), tolerance: .milliseconds(50)) }
        let span = PilotPerf.begin("Refresh everything"); defer { PilotPerf.end(span) }
        let first = lastChecked == nil          // the first load since launch
        await wakeReminders()

        let range = eventRange
        async let calendarProblems = loadCalendars(from: range.from, to: range.to)
        let before = Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" })
        var problems = await loadInboxes(quiet: quiet)
        await SenderRules.shared.rescueAllowed(self)          // (5.0) always-allowed senders back out of Spam
        Task { await SpamFilter.shared.keepLearning(self) }          // (5.1) learns from your Spam folders
        Task { await SenderRules.shared.syncFilters(self) }
        // (At launch, mail that came in while the app was closed doesn't set off VIP alerts all at once.)
        CalmMail.shared.mailArrived(self, before: first ? [] : before)
        if !first { BackgroundMode.shared.newMail(self, before: before) }   // (5.5) while tucked in the menu bar
        if !first { await SignInCodes.shared.scan(self, before: before) }    // (6.1)
        problems += await loadSavedLists()
        problems += await calendarProblems

        lastChecked = Date()
        errorMessage = problems.isEmpty ? nil : problems.joined(separator: "\n")
        if !searchText.isEmpty { await runSearch() }
        if let f = currentFolder { await openFolder(f) }
        saveLaunchSnapshot()
        DraftStore.shared.model = self                            // (6.0) drafts can sync from launch, not the first check
        Task { await DraftStore.shared.pullFromServers() }
        Task { await backgroundRefresh(first: first) }
    }

    /// Quick check for new mail: just the inboxes (and the open folder). Used by the Check Mail button.
    func checkMail(quiet: Bool = false) async {
        // (8.6) Asked while a check or refresh is running: one more check runs after it, so mail that
        // arrived in the meantime isn't missed. (Automatic checks just skip: the next one is soon anyway.)
        if isCheckingMail || isLoading {
            guard !quiet else { return }
            guard !checkQueued else { await waitWhile { self.isCheckingMail || self.isLoading }; return }
            checkQueued = true
            await waitWhile { self.isCheckingMail || self.isLoading }
            checkQueued = false
            guard !isCheckingMail && !isLoading else { return }
        }
        isCheckingMail = true
        defer { isCheckingMail = false }
        let span = PilotPerf.begin("Check mail"); defer { PilotPerf.end(span) }
        await wakeReminders()
        let before = Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" })
        let problems = await loadInboxes(quiet: quiet)
        await SenderRules.shared.rescueAllowed(self)          // at most every 10 minutes
        Task { await SpamFilter.shared.keepLearning(self) }          // at most every half hour
        CalmMail.shared.mailArrived(self, before: before)
        BackgroundMode.shared.newMail(self, before: before)
        await SignInCodes.shared.scan(self, before: before)      // (6.1) a sign-in code goes on the clipboard
        lastChecked = Date()
        DraftStore.shared.model = self
        await DraftStore.shared.retryOrphans()
        Task { await DraftStore.shared.pullFromServers() }       // (6.0) drafts from elsewhere, at most once a minute
        if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
        if Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" }) != before {
            saveLaunchSnapshot()
            Task { await prefetchMessages() }
        }
        if let f = currentFolder { await openFolder(f) }
    }

    /// (6.1) Between the regular checks, every 30 seconds: just the Gmail inboxes (iCloud already says the moment
    /// mail arrives), so sign-in codes and new mail turn up quickly. Settings → Capture → Keep it ready.
    func quickGmailCheck() async {
        guard SignInCodes.fastGmail, !isCheckingMail && !isLoading else { return }
        let gmail = accounts.filter { $0.imap == nil }
        guard !gmail.isEmpty else { return }
        isCheckingMail = true
        defer { isCheckingMail = false }
        // (8.5) First one tiny question per account: has anything changed since last time? Only the accounts
        // that say yes get their Inbox list downloaded. Most of the time the answer is no, and that's all.
        // (8.5.2) Each account's job stores its own answer (see allAtOnce), to avoid a Swift bug in archived builds.
        struct Mark: Sendable { let email: String; let mark: String? }
        let apis: [(String, GmailAPI)] = gmail.compactMap { a in (mail(a.email) as? GmailAPI).map { (a.email, $0) } }
        let answers: [Mark] = await allAtOnce(apis) { job in
            let mark = try? await job.1.profile().historyId
            return Mark(email: job.0, mark: mark)
        }
        var marks: [String: String] = [:]
        for a in answers { if let m = a.mark { marks[a.email] = m } }
        let changed = gmail.filter { a in
            guard let mark = marks[a.email] else { return false }      // couldn't ask (offline): wait for the next check
            return gmailMarks[a.email] != mark
        }
        guard !changed.isEmpty else { return }
        let before = Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" })
        let problems = await loadInboxes(quiet: true, only: changed)
        for a in changed where !problems.contains(where: { $0.contains(a.email) }) { gmailMarks[a.email] = marks[a.email] }
        guard Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" }) != before else { return }
        CalmMail.shared.mailArrived(self, before: before)
        BackgroundMode.shared.newMail(self, before: before)
        await SignInCodes.shared.scan(self, before: before)
        saveLaunchSnapshot()
        Task { await prefetchMessages() }
    }

    /// (8.5) Each Gmail account's change marker when its Inbox was last downloaded by the quick check.
    @ObservationIgnored private var gmailMarks: [String: String] = [:]

    /// (8.6) A refresh or mail check is waiting to run after the current one.
    @ObservationIgnored private var refreshQueued = false
    @ObservationIgnored private var checkQueued = false

    /// Waits (a fifth of a second at a time, two minutes at most) while `busy` says so.
    private func waitWhile(_ busy: () -> Bool) async {
        var waited = 0
        while busy() && waited < 600 {
            try? await Task.sleep(for: .milliseconds(200), tolerance: .milliseconds(50))
            waited += 1
        }
    }

    /// From the start of last month (so the month view can show recent weeks) to a few months ahead.
    private var eventRange: (from: Date, to: Date) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let thisMonth = cal.date(from: cal.dateComponents([.year, .month], from: today)) ?? today
        let from = cal.date(byAdding: .month, value: -1, to: thisMonth) ?? today
        let to = cal.date(byAdding: .month, value: max(cascadeMonths, 3), to: today) ?? today.addingTimeInterval(90 * 86400)
        return (from, to)
    }

    /// Every account's inbox at once. Returns any problems. (5.5) Reports each account to the mail-check panel.
    /// `only`: (6.1) just these accounts (the 30-second Gmail checks).
    private func loadInboxes(quiet: Bool = false, only: [Account]? = nil) async -> [String] {
        let list = only ?? accounts
        let emails = list.map(\.email)
        MailCheckProgress.shared.begin(list, quiet: quiet)
        let problems = await withTaskGroup(of: String?.self) { group in
            for e in emails { group.addTask { await self.loadInbox(e) } }
            var problems: [String] = []
            for await p in group { if let p { problems.append(p) } }
            return problems
        }
        MailCheckProgress.shared.finishAccounts()
        return problems
    }

    /// One account's inbox, shown as soon as it arrives (the other accounts don't hold it up).
    private func loadInbox(_ email: String) async -> String? {
        guard let svc = mail(email) else { MailCheckProgress.shared.skip(email); return nil }
        MailCheckProgress.shared.checking(email)
        do {
            let loaded = try await svc.threads(labelID: "INBOX", query: nil, max: inboxLimit)
            guard account(email) != nil else { MailCheckProgress.shared.skip(email); return nil }       // removed while loading
            if loaded.count >= inboxLimit { inboxFull.insert(email) } else { inboxFull.remove(email) }
            // (5.0) Blocked senders' mail goes to Spam instead of showing up.
            let fresh = VisualRuleBuilderStore.shared.screen(
                Screener.shared.screen(            // (7.5) kept-out first-time senders to the archive
                    MuteStore.shared.screen(SenderRules.shared.screen(loaded, model: self), model: self), model: self),   // (5.3) and muted ones to Deleted Items
                model: self
            )
            .filter { !SnoozeManager.shared.isSnoozed($0.id, groupKey: groupKey(for: $0.id)) }
            SpamFilter.shared.review(fresh)                      // (5.1) "Probably spam" badges
            // A conversation with new messages: its saved copy in memory is out of date.
            let old = Dictionary(inboxThreads.filter { $0.account == email }.map { ($0.id, $0.messageCount) },
                                 uniquingKeysWith: { a, _ in a })
            for t in fresh where old[t.id].map({ $0 != t.messageCount }) ?? false { messageCache[t.id] = nil }
            let changed = fresh.filter { old[$0.id] != $0.messageCount }.count
            inboxThreads = inboxThreads.filter { $0.account != email } + fresh
            SelfNotes.shared.process(fresh, model: self)           // (9.3) notes to yourself ("to do" / "calendar")
            CalmMail.shared.updateDelivery(self, notify: false)    // so held-back mail never flashes up
            MailCheckProgress.shared.done(email, new: changed, total: fresh.count)
            return nil
        } catch {
            MailCheckProgress.shared.failed(email, error)
            return "\(email) mail: \(error.localizedDescription)"
        }
    }

    /// The Reminder (Upcoming) and Set Aside lists, every account at once.
    private func loadSavedLists() async -> [String] {
        let emails = accounts.map(\.email)
        return await withTaskGroup(of: String?.self) { group in
            for e in emails { group.addTask { await self.loadSavedLists(e) } }
            var problems: [String] = []
            for await p in group { if let p { problems.append(p) } }
            return problems
        }
    }

    private func loadSavedLists(_ email: String) async -> String? {
        guard let svc = mail(email) else { return nil }
        do {
            let reminderID = try await systemLabel(Config.reminderLabelName, for: email)
            let asideID = try await systemLabel(Config.setAsideLabelName, for: email)
            async let r = svc.threads(labelID: reminderID, query: nil, max: 100)
            async let s = svc.threads(labelID: asideID, query: nil, max: 100)
            let (waiting, aside) = try await (r, s)
            guard account(email) != nil else { return nil }
            reminderThreads = reminderThreads.filter { $0.account != email } + waiting
            setAsideThreads = setAsideThreads.filter { $0.account != email } + aside
            return nil
        } catch {
            return "\(email) lists: \(error.localizedDescription)"
        }
    }

    /// Google calendars (every account and every calendar at once), plus Apple Calendar.
    private func loadCalendars(from: Date, to: Date) async -> [String] {
        // (8.5.2) A struct, and each account's job stores its own answer (see allAtOnce): returning a
        // (email, …) tuple from a do/catch is what a Swift bug breaks in archived builds.
        struct Loaded: Sendable {
            let email: String; let cals: [CalListEntry]; let events: [CalEvent]
            let failed: [String]          // (8.6) "account|calendar" for calendars whose events couldn't load
            let problems: [String]
            let reached: Bool
        }
        struct OneCalendar: Sendable { let entry: CalListEntry; let events: [CalEvent]?; let problem: String? }
        let hidden = hiddenCalendars
        let google = accounts.compactMap { a in clients[a.email].map { (a.email, $0) } }
        let results: [Loaded] = await allAtOnce(google) { job in
            let (email, client) = job
            let api = CalendarAPI(client: client)
            let loaded: Loaded
            do {
                let cals = try await api.calendars()
                let shown = cals.filter { !hidden.contains("\(email)|\($0.id)") }
                let lists: [OneCalendar] = await allAtOnce(shown) { entry in
                    let one: OneCalendar
                    do { one = OneCalendar(entry: entry, events: try await api.events(in: entry, from: from, to: to), problem: nil) }
                    catch { one = OneCalendar(entry: entry, events: nil, problem: error.localizedDescription) }
                    return one
                }
                let bad = lists.filter { $0.events == nil }
                loaded = Loaded(email: email, cals: cals, events: lists.flatMap { $0.events ?? [] },
                                failed: bad.map { "\(email)|\($0.entry.id)" },
                                problems: bad.map { "\(email) calendar “\($0.entry.name)”: \($0.problem ?? "couldn't load")" },
                                reached: true)
            } catch {
                loaded = Loaded(email: email, cals: [], events: [], failed: [],
                                problems: ["\(email) calendar: \(error.localizedDescription)"], reached: false)
            }
            return loaded
        }
        var problems: [String] = []
        var fresh: [CalEvent] = []
        var unreachable = Set<String>()
        var failed = Set<String>()
        for r in results {
            problems += r.problems
            if r.reached { calendars[r.email] = r.cals; fresh += r.events; failed.formUnion(r.failed) }
            else { unreachable.insert(r.email) }
        }
        // Accounts that couldn't be reached, and (8.6) single calendars that couldn't load, keep the events
        // they showed before, instead of looking empty.
        let kept = events.filter { unreachable.contains($0.account) || failed.contains("\($0.account)|\($0.calendarID)") }
        let apple = await loadAppleEvents(from: from, to: to)
        events = (kept + fresh + apple).sorted { $0.start < $1.start }   // (kept sorted: nextEvent relies on it)
        return problems
    }

    /// The less-used parts, after mail and calendars are on screen. Spaced out at launch so they
    /// never compete with what you're looking at.
    private func backgroundRefresh(first: Bool) async {
        if first { try? await Task.sleep(for: .seconds(2), tolerance: .seconds(0.5)) }
        // Folders and labels rarely change: at launch, for new accounts, then about once an hour.
        let stale = foldersLoadedAt.map { Date().timeIntervalSince($0) > 3600 } ?? true
        let emails = accounts.map(\.email).filter { stale || labels[$0] == nil }
        if stale { foldersLoadedAt = Date() }
        await withTaskGroup(of: Void.self) { group in
            for e in emails { group.addTask { await self.loadFolders(e) } }
        }
        // Recent Sent mail, for Waiting On.
        await withTaskGroup(of: Void.self) { group in
            for e in accounts.map(\.email) { group.addTask { await self.loadSent(e) } }
        }
        CalmMail.shared.checkWaiting(self)
        if first { try? await Task.sleep(for: .seconds(3), tolerance: .seconds(0.5)) }
        // Spot repeating events that are routines, and learn the rules behind the ones already moved.
        await RoutineStore.shared.loadAllRules(model: self)
        await RoutineStore.shared.detect(model: self)
        if first { try? await Task.sleep(for: .seconds(3), tolerance: .seconds(0.5)) }
        await prefetchMessages()
        saveLaunchSnapshot()
    }

    private func loadSent(_ email: String) async {
        guard let svc = mail(email), let list = try? await svc.threads(labelID: "SENT", query: nil, max: 30),
              account(email) != nil else { return }
        sentThreads = sentThreads.filter { $0.account != email } + list
    }

    // MARK: - The launch snapshot

    /// Shows what was on screen last time, before anything has loaded.
    private func showLaunchSnapshot() {
        guard let s = LaunchCache.load() else { return }
        let known = Set(accounts.map(\.email))
        inboxThreads = s.inbox.filter { known.contains($0.account) }
        reminderThreads = s.reminders.filter { known.contains($0.account) }
        setAsideThreads = s.aside.filter { known.contains($0.account) }
        sentThreads = s.sent.filter { known.contains($0.account) }
        events = s.events.filter { known.contains($0.account) || (useAppleCalendar && $0.account == AppleCalendar.accountKey) }
            .sorted { $0.start < $1.start }
        // Gmail summaries that haven't changed since then won't be downloaded again.
        SummaryCache.shared.seed(s.summaries.filter { known.contains($0.account) })
        CalmMail.shared.updateDelivery(self, notify: false)
    }

    /// Saves the lists for next launch (in the background; when quitting, right away).
    func saveLaunchSnapshot(waitUntilWritten: Bool = false) {
        guard !accounts.isEmpty else { return }
        let lists = inboxThreads + reminderThreads + setAsideThreads + sentThreads
        let s = LaunchSnapshot(inbox: inboxThreads, reminders: reminderThreads, aside: setAsideThreads,
                               sent: sentThreads, events: events,
                               summaries: SummaryCache.shared.entries(for: Set(lists.map(\.id))))
        LaunchCache.save(s, waitUntilWritten: waitUntilWritten)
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

    /// Built-in folders are always listed; your labels / folders are added when they load.
    func loadFolders(_ email: String) async {
        if folders[email] == nil { folders[email] = defaultFolders(email) }
        guard let svc = mail(email) else { folderErrors[email] = "Not signed in"; return }
        do {
            folders[email] = try await svc.folders()
            labels[email] = try await svc.labels()
                .filter { $0.isUserLabel && !$0.name.hasPrefix("Pilot/") }
                .sorted { $0.name.lowercased() < $1.name.lowercased() }
            folderErrors[email] = nil
        } catch {
            folderErrors[email] = error.localizedDescription
            ProblemLog.shared.note("Folders", "\(email): \(error.localizedDescription)")      // (8.1)
        }
    }

    /// What the sidebar shows before an account's folders have loaded.
    func defaultFolders(_ email: String) -> [MailFolder] {
        if account(email)?.isIMAP == true {
            return [MailFolder(account: email, labelID: "INBOX", name: "Inbox", path: "Inbox", depth: 0, icon: "tray")]
        }
        return MailFolder.system(for: email)
    }

    /// Shows a folder/label (Inbox, Sent, Trash, your labels…) in the mail list.
    func openFolder(_ folder: MailFolder) async {
        let span = PilotPerf.begin("Open folder"); defer { PilotPerf.end(span) }
        if currentFolder?.id != folder.id { folderThreads = []; folderLimit = 100; folderFull = false }
        currentFolder = folder
        searchResults = nil
        if folder.isUnified {
            // Sent / Deleted Items across every account in the unified view.
            isLoadingFolder = folderThreads.isEmpty
            defer { isLoadingFolder = false }
            var all: [MailThread] = []
            var problems: [String] = []
            var full = false
            let each = folderLimit * 60 / 100            // 60 per account to start, more with "Load more"
            for a in includedAccounts {
                guard let svc = mail(a.email) else { continue }
                do {
                    let got = try await svc.threads(labelID: folder.labelID, query: nil, max: each)
                    if got.count >= each { full = true }
                    all += got
                }
                catch { problems.append("\(a.email): \(error.localizedDescription)") }
            }
            if currentFolder?.id == folder.id { folderThreads = all.sorted { $0.date > $1.date }; folderFull = full }
            if !problems.isEmpty { errorMessage = "\(folder.name): " + problems.joined(separator: "\n") }
            return
        }
        guard let svc = mail(folder.account) else { return }
        isLoadingFolder = folderThreads.isEmpty       // "Load more" keeps the list showing while it works
        defer { isLoadingFolder = false }
        do {
            let threads = try await svc.threads(labelID: folder.labelID, query: nil, max: folderLimit)
            if currentFolder?.id == folder.id { folderThreads = threads; folderFull = threads.count >= folderLimit }
        } catch { errorMessage = "\(folder.path): \(error.localizedDescription)" }
    }

    // MARK: - Load more (4.5)

    /// Whether the list on screen might have older conversations to show.
    var canLoadMore: Bool {
        guard searchResults == nil else { return false }
        if currentFolder != nil { return folderFull && folderLimit < AppModel.maxListSize }
        return mailFilter == .inbox && !inboxFull.isEmpty && inboxLimit < AppModel.maxListSize
    }

    /// Fetches the next 100 older conversations for the list you're looking at (the inbox or a folder).
    func loadMore() async {
        guard canLoadMore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        if let f = currentFolder {
            folderLimit = min(folderLimit + 100, AppModel.maxListSize)
            await openFolder(f)
        } else {
            inboxLimit = min(inboxLimit + 100, AppModel.maxListSize)
            let problems = await loadInboxes()
            if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
        }
    }

    // MARK: - Saved searches (4.5)

    /// Runs a saved search: fills in the search box and shows the results.
    func runSaved(_ s: SavedSearch) async {
        quietSearchText = true
        searchText = s.query
        await runSearch()
        quietSearchText = false
    }

    func closeFolder() {
        currentFolder = nil
        folderThreads = []
    }

    /// The ID of one of the app's own labels (Gmail) or folders (IMAP), creating it the first time.
    func systemLabel(_ name: String, for email: String) async throws -> String {
        if let id = systemLabels[email]?[name] { return id }
        guard let svc = mail(email) else { throw APIError.notSignedIn(email) }
        let id = try await svc.labelID(named: name)
        systemLabels[email, default: [:]][name] = id
        return id
    }

    // MARK: - Search

    /// Runs a Boolean search across every included account.
    /// Starts a search, stopping any search still running (pressing Return twice, or searching again quickly).
    func runSearch() async {
        searchTask?.cancel()
        let task = Task { await performSearch() }
        searchTask = task
        await task.value
    }
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    private func performSearch() async {
        let text = searchText.trimmingCharacters(in: .whitespaces)
        // (8.6) A search with a mistake in it (an unclosed bracket, OR with nothing after it) says so,
        // instead of quietly searching for only part of it.
        if !text.isEmpty, let problem = SearchExpr.problem(in: text) {
            searchProblem = problem
            searchResults = []
            highlightTerms = []
            return
        }
        searchProblem = nil
        guard !text.isEmpty, let expr = SearchExpr.parse(text) else { searchResults = nil; highlightTerms = []; return }
        isSearching = true
        defer { isSearching = false }
        let span = PilotPerf.begin("Search"); defer { PilotPerf.end(span) }
        // Every account at once.
        let services = includedAccounts.compactMap { a in mail(a.email).map { (a.email, $0) } }
        // (8.5.2) Each account's job stores its own answer (see allAtOnce): the archived app crashed here.
        let results: [AccountAnswer<[MailThread]>] = await allAtOnce(services) { job in
            let (email, svc) = job
            let result: Result<[MailThread], Error>
            do { result = .success(try await svc.search(expr, max: 50)) } catch { result = .failure(error) }
            return AccountAnswer(email: email, result: result)
        }
        // A newer search started while this one ran: let that one show its results.
        guard !Task.isCancelled, text == searchText.trimmingCharacters(in: .whitespaces) else { return }
        var out: [MailThread] = []
        for answer in results {
            switch answer.result {
            case .success(let list): out += list
            case .failure(let error): errorMessage = "Search in \(answer.email): \(error.localizedDescription)"
            }
        }
        searchResults = out.sorted { $0.date > $1.date }
        highlightTerms = expr.highlightTerms
    }

    func clearSearch() {
        highlightTerms = []
        searchText = ""
        searchResults = nil
        searchProblem = nil
    }

    // MARK: - Building conversations

    /// Which merge group (if any) a thread belongs to.
    func groupKey(for threadKey: String) -> String? {
        groups.first { $0.memberKeys.contains(threadKey) }?.id
    }

    func memberKeys(_ conversationKey: String) -> [String] {
        let base = groups.first(where: { $0.id == conversationKey })?.memberKeys ?? [conversationKey]
        // (9.3) Acting on an email acts on its copies in your other accounts too.
        let twins = base.flatMap { twinsOf[$0] ?? [] }
        return twins.isEmpty ? base : base + twins.filter { !base.contains($0) }
    }

    /// (9.3) Works out which conversations are the same email in another of your accounts.
    private func recomputeTwins() {
        var twins: [String: [String]] = [:]
        for list in [inboxThreads, reminderThreads, setAsideThreads] where list.count > 1 {
            for (k, v) in MailDedupe.collapse(list).twins { twins[k, default: []].append(contentsOf: v) }
        }
        var hidden: [String: String] = [:]
        for (kept, copies) in twins { for c in copies { hidden[c] = kept } }
        if twins != twinsOf { twinsOf = twins }
        if hidden != hiddenTwins { hiddenTwins = hidden }
    }

    /// Lookups for building a list, made once per list instead of once per conversation,
    /// so long inboxes with lots of to-dos and merges stay quick to draw.
    struct ListIndex {
        var groupOf: [String: String] = [:]       // thread key -> its merge group
        var members: [String: [String]] = [:]     // merge group -> its thread keys
        var titles: [String: String] = [:]        // merge group -> its title
        var todos: [String: [TodoItem]] = [:]     // conversation key -> its open to-dos

        /// Same answer as AppModel.openTodos(for:).
        func openTodos(_ key: String) -> [TodoItem] {
            guard let m = members[key] else { return todos[key] ?? [] }
            return Set(m + [key]).flatMap { todos[$0] ?? [] }
        }
    }

    func listIndex() -> ListIndex {
        var ix = ListIndex()
        for g in groups {
            if ix.members[g.id] == nil { ix.members[g.id] = g.memberKeys; ix.titles[g.id] = g.title }
            for k in g.memberKeys where ix.groupOf[k] == nil { ix.groupOf[k] = g.id }
        }
        for t in todos where t.isLive && !t.done {
            if let k = t.conversationKey { ix.todos[k, default: []].append(t) }
        }
        return ix
    }

    /// Turns Gmail threads into conversations, combining merged ones.
    func conversations(from threads: [MailThread]) -> [Conversation] {
        conversations(from: threads, listIndex())
    }

    func conversations(from threads: [MailThread], _ ix: ListIndex) -> [Conversation] {
        var byKey: [String: [MailThread]] = [:]
        var order: [String] = []
        // (9.3) Leave out a copy only when the kept copy is in the same list (a single account's folder shows its own).
        let present = hiddenTwins.isEmpty ? [] : Set(threads.map(\.id))
        for t in threads where !(hiddenTwins[t.id].map(present.contains) ?? false) {
            let key = ix.groupOf[t.id] ?? t.id
            if byKey[key] == nil { order.append(key) }
            if !(byKey[key]?.contains(where: { $0.id == t.id }) ?? false) { byKey[key, default: []].append(t) }
        }
        return order.compactMap { key in
            guard let ts = byKey[key], let newest = ts.max(by: { $0.date < $1.date }) else { return nil }
            return Conversation(id: key, threads: ts, title: ix.titles[key] ?? newest.subject)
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
    /// (8.4) `index`: pass one in when working out several tabs at once, so the lookups are built only once.
    func mailSections(_ tab: MailFilter? = nil, index: ListIndex? = nil) -> [ConversationSection] {
        let ix = index ?? listIndex()
        if tab == nil, let f = currentFolder {
            let title = f.isUnified ? "\(f.name) · all accounts" : "\(f.path) · \(f.account)"
            return [ConversationSection(title: title, items: applyFilters(conversations(from: folderThreads, ix), ix))]
        }
        if tab == nil, let results = searchResults {
            return [ConversationSection(title: "\(results.count) search results", items: applyFilters(conversations(from: results, ix), ix))]
        }
        let included = Set(includedAccounts.map(\.email))
        let calm = CalmMail.shared
        let screener = Screener.shared
        // The Inbox leaves out: conversations waiting for the next delivery, and (if you like) newsletters,
        // unless they have open to-dos or a project. Only worked out for the tabs that use it.
        func inbox() -> [Conversation] {
            conversations(from: inboxThreads.filter { t in
                guard included.contains(t.account), !calm.held.contains(t.id) else { return false }
                // (9.3) Emails from yourself go to the Notes tab instead of the Inbox.
                if SelfNotes.shared.isNote(t, model: self) { return false }
                // (7.2) Receipts go to their own tab (they often have unsubscribe links too, so they come first).
                let receipt = Receipts.shared.outOfInbox && Receipts.shared.isReceipt(t)
                // (7.5) New senders wait on the Screener tab; kept-out ones are on their way to the archive.
                let screened = screener.isOn && (screener.isWaiting(t, self) || screener.isKeptOut(t.fromAddress))
                guard screened || receipt || (calm.newslettersOutOfInbox && calm.isNewsletter(t, self)) else { return true }
                let key = ix.groupOf[t.id] ?? t.id
                return !ix.openTodos(key).isEmpty || metas[key]?.projectID != nil
            }, ix)
            .filter { !(metas[$0.id]?.isWaiting ?? false) && !(metas[$0.id]?.setAside ?? false) }
        }
        let cal = Calendar.current

        switch tab ?? mailFilter {
        case .inbox:
            return [ConversationSection(title: "Inbox", items: applyFilters(inbox(), ix))]

        case .notes:
            let notes = conversations(from: inboxThreads.filter { included.contains($0.account) && SelfNotes.shared.isNote($0, model: self) }, ix)
            return [ConversationSection(title: "Notes", items: applyFilters(notes, ix))]

        case .waiting:
            return waitingSections(included, index: ix).map { ConversationSection(title: $0.title, items: applyFilters($0.items, ix, keepOrder: true)) }

        case .screener:                                   // (7.5)
            return screenerSections(included, index: ix).compactMap { s in
                let items = applyFilters(s.items, ix, keepOrder: true)
                return items.isEmpty ? nil : ConversationSection(title: s.title, items: items, screenerSender: s.screenerSender)
            }

        case .receipts:                                   // (7.2)
            return receiptSections(included, index: ix).compactMap { s in
                let items = applyFilters(s.items, ix, keepOrder: true)
                return items.isEmpty ? nil : ConversationSection(title: s.title, items: items)
            }

        case .newsletters:
            return newsletterSections(included, index: ix).compactMap { s in
                let items = applyFilters(s.items, ix, keepOrder: true)
                return items.isEmpty ? nil : ConversationSection(title: s.title, items: items, newsletterSender: s.newsletterSender)
            }

        case .today:
            let now = Date()
            let pool = conversations(from: (inboxThreads + reminderThreads + setAsideThreads).filter { included.contains($0.account) }, ix)
            let dueToday = pool.filter { c in
                ix.openTodos(c.id).contains { ($0.dueDate.map { cal.isDateInToday($0) || $0 < now } ?? false) }
            }
            let backLater = pool.filter { c in
                guard let r = metas[c.id]?.remindAt else { return false }
                return r > now && cal.isDateInToday(r)
            }
            let arrived = inbox().filter { cal.isDateInToday($0.date) }
            return [
                ConversationSection(title: "To-dos due today", items: applyFilters(dueToday, ix)),
                ConversationSection(title: "Coming back later today", items: applyFilters(backLater, ix)),
                ConversationSection(title: "Arrived today", items: applyFilters(arrived, ix))
            ].filter { !$0.items.isEmpty }

        case .setAside:
            let aside = conversations(from: setAsideThreads.filter { included.contains($0.account) }, ix)
            return [ConversationSection(title: "Set aside", items: applyFilters(aside, ix))]

        case .upcoming:
            let waiting = conversations(from: reminderThreads.filter { included.contains($0.account) }, ix)
                .sorted { (metas[$0.id]?.remindAt ?? .distantFuture) < (metas[$1.id]?.remindAt ?? .distantFuture) }
            var buckets: [String: [Conversation]] = [:]
            var order: [String] = []
            for c in waiting {
                let title = dayTitle(metas[c.id]?.remindAt)
                if buckets[title] == nil { order.append(title) }
                buckets[title, default: []].append(c)
            }
            return order.map { ConversationSection(title: $0, items: applyFilters(buckets[$0] ?? [], ix, keepOrder: true)) }
        }
    }

    private func applyFilters(_ list: [Conversation], _ ix: ListIndex, keepOrder: Bool = false) -> [Conversation] {
        var out = list
        if unreadOnly { out = out.filter(\.unread) }
        if withTodosOnly { out = out.filter { !ix.openTodos($0.id).isEmpty } }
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

    func count(_ filter: MailFilter, index: ListIndex? = nil) -> Int {      // (8.4)
        mailSections(filter, index: index).reduce(0) { $0 + $1.items.count }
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
        keepUnread.remove(conversation.id)
        let unread = conversation.threads.filter(\.unread)
        guard !unread.isEmpty else { return }
        try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
        // Cancelled = you clicked away. keepUnread = you marked a message unread while reading.
        guard !Task.isCancelled, !keepUnread.contains(conversation.id) else { return }
        setUnreadLocally(conversation, unread: false)
        for t in unread {
            try? await mail(t.account)?.modify(t.threadID, add: [], remove: ["UNREAD"])
            updateCachedMessages(t.id) { $0.unread = false }
        }
    }

    /// Marks one message (not the whole conversation) as unread or read.
    func setMessageUnread(_ message: MailMessage, in conversation: Conversation, unread: Bool) async {
        let key = "\(message.account)|\(message.threadID)"
        updateCachedMessages(key) { if $0.id == message.id { $0.unread = unread } }
        if unread {
            keepUnread.insert(conversation.id)
            setUnreadLocally(conversation, unread: true)
        } else if !(messageCache[key]?.contains(where: \.unread) ?? false) {
            setUnreadLocally(conversation, unread: false)
        }
        do { try await mail(message.account)?.setMessageUnread(message, unread) }
        catch { errorMessage = "Couldn't change read status: \(error.localizedDescription)" }
    }

    /// Changes the saved copy of a conversation's messages (in memory and on disk).
    private func updateCachedMessages(_ key: String, _ change: (inout MailMessage) -> Void) {
        guard var msgs = messageCache[key] ?? MessageCache.load(key) else { return }
        for i in msgs.indices { change(&msgs[i]) }
        messageCache[key] = msgs
        used(key)
        MessageCache.save(key, msgs)
    }

    /// The saved copy, if it has the same number of messages Gmail reports (nil = needs downloading).
    private func cachedMessages(_ key: String, expectedCount: Int?) -> [MailMessage]? {
        if let mem = messageCache[key], expectedCount == nil || mem.count == expectedCount { used(key); return mem }
        if let disk = MessageCache.load(key), !disk.isEmpty, expectedCount == nil || disk.count == expectedCount {
            messageCache[key] = disk
            used(key)
            return disk
        }
        return nil
    }

    /// Keeps the most recently used conversations in memory; older ones are read back from disk when needed.
    private func used(_ key: String) {
        if let i = cacheOrder.lastIndex(of: key) { cacheOrder.remove(at: i) }
        cacheOrder.append(key)
        guard cacheOrder.count > cacheLimit else { return }
        let drop = cacheOrder.prefix(cacheOrder.count - cacheLimit)
        cacheOrder.removeFirst(drop.count)
        for k in drop { messageCache[k] = nil }
    }

    /// Downloads a thread's messages for other features (to-do notes). Same as opening it, without showing it.
    func downloadMessagesFor(key: String) async -> [MailMessage]? { await downloadMessages(key) }

    @discardableResult
    private func downloadMessages(_ key: String, keepInMemory: Bool = true) async -> [MailMessage]? {
        guard let svc = mail(forKey: key) else { return nil }
        let threadID = String(key.split(separator: "|").last ?? "")
        do {
            let msgs = try await svc.messages(threadID: threadID)
            if keepInMemory || messageCache[key] != nil { messageCache[key] = msgs; used(key) }
            MessageCache.save(key, msgs)
            return msgs
        } catch {
            if keepInMemory { errorMessage = error.localizedDescription }   // (quiet for background downloads)
            return nil
        }
    }

    /// Quietly downloads the newest inbox conversations ahead of time, so they open instantly.
    /// They go to disk only (opening one from disk is instant too), which keeps memory use down.
    func prefetchMessages() async {
        guard !isPrefetching else { return }
        isPrefetching = true
        defer { isPrefetching = false }
        let newest = inboxThreads.sorted { $0.date > $1.date }.prefix(30)
        // First work out which ones need downloading, so the mail-check panel can count them (5.5).
        var need: [String] = []
        for t in newest {
            if messageCache[t.id]?.count == t.messageCount { continue }
            let key = t.id
            // Checking the saved copy happens off the main thread, so scrolling stays smooth.
            let saved = await Task.detached(priority: .utility) { MessageCache.load(key)?.count }.value
            if saved == t.messageCount { continue }
            need.append(t.id)
        }
        guard !need.isEmpty else { return }
        let progress = MailCheckProgress.shared
        progress.downloading(done: 0, of: need.count)
        for (i, id) in need.enumerated() {
            await downloadMessages(id, keepInMemory: false)
            progress.downloading(done: i + 1, of: need.count)
            try? await Task.sleep(for: .milliseconds(150), tolerance: .milliseconds(50))   // gentle on Gmail's rate limits
        }
    }

    func setUnreadLocally(_ conversation: Conversation, unread: Bool) {
        let ids = Set(conversation.threads.map(\.id))
        func fix(_ list: inout [MailThread]) {
            for i in list.indices where ids.contains(list[i].id) && list[i].unread != unread {
                list[i].unread = unread
            }
        }
        fix(&inboxThreads); fix(&reminderThreads); fix(&setAsideThreads); fix(&folderThreads); fix(&sentThreads)
        if var r = searchResults { fix(&r); searchResults = r }
    }

    /// Downloads inline images so they can be shown inside the email (once; reopening uses the copy in memory).
    func loadInlineImages(_ message: MailMessage) async -> [String: Data] {
        // (8.6) Kept in memory by account and email, the same as on disk.
        let key = "\(message.account)|\(message.id)"
        if let hit = inlineImages[key] { return hit }
        var out: [String: Data] = [:]
        // (6.0) Saved on this Mac from an earlier time?
        if let saved = await InlineImageStore.shared.load(key), Set(saved.keys) == Set(message.inline.keys) {
            out = saved
        } else {
            guard let svc = mail(message.account) else { return [:] }
            for (cid, info) in message.inline {
                if let d = try? await svc.attachment(messageID: info.messageID, attachmentID: info.attachmentID) {
                    out[cid] = d
                }
            }
            guard out.count == message.inline.count else { return out }    // something failed: try again next time
            InlineImageStore.shared.save(out, for: key)
        }
        inlineImages[key] = out
        inlineOrder.append(key)
        // About 40 MB at most.
        var bytes = inlineImages.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } }
        while bytes > 40_000_000 || inlineOrder.count > 60, inlineOrder.count > 1 {
            let old = inlineOrder.removeFirst()
            bytes -= inlineImages[old]?.values.reduce(0) { $0 + $1.count } ?? 0
            inlineImages[old] = nil
        }
        return out
    }

    func downloadAttachment(_ a: AttachmentInfo, account: String) async -> Data? {
        guard let svc = mail(account) else { return nil }
        do { return try await svc.attachment(messageID: a.messageID, attachmentID: a.attachmentID) }
        catch { errorMessage = error.localizedDescription; return nil }
    }

    /// (7.0) An email's attachments, ready to go out again (for Forward). Any that fail are left out (and said so).
    func outgoingAttachments(of m: MailMessage) async -> [MIME.OutgoingAttachment] {
        var out: [MIME.OutgoingAttachment] = []
        for a in m.attachments {
            if let data = await downloadAttachment(a, account: m.account) { out.append(.init(filename: a.filename, data: data)) }
        }
        return out
    }
}
