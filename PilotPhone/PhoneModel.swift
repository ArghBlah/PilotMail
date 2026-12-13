import SwiftUI
import UIKit
import AuthenticationServices
import UserNotifications

// MARK: - The iPhone's mail model (iPhone 1.0 – 4.1)
//
// Phase 1 is reading and tidying: your Inboxes from every account in one list, open a conversation,
// archive, delete, mark read or unread. Each move waits 5 seconds (with Undo) before it reaches the server.
// Accounts are added on the iPhone itself (its Keychain is separate from the Mac's). The list is saved,
// so the app opens instantly on what you saw last, then checks for new mail.
//
// Phase 2 (2.0) is writing: new messages, Reply, Reply All, Forward. A sent message waits a few seconds
// (Settings → Undo Send) so you can take it back. Drafts are kept on the iPhone and copied to the account's
// Drafts folder, so your Mac sees them too. A message that couldn't be sent waits in Drafts, never lost.
//
// Phase 3 (3.0) adds your calendar for the Today screen. To-dos live in PhoneTodos.swift.
// Phase 4 (4.0) adds folders, Move to…, Move to Inbox and searching all mail.
// 4.1 adds Calm Mail (PhoneCalm.swift): only the calm Inbox counts on the app icon.

/// Opens the writing sheet.
struct ComposeRequest: Identifiable {
    let id = UUID()
    var draft: PhoneDraft
    /// When forwarding: the email whose attachments come along.
    var forwardFrom: MailMessage? = nil
}

@MainActor @Observable
final class PhoneModel {
    var accounts: [Account] = [] { didSet { saveAccounts() } }
    var inbox: [MailThread] = []
    /// (9.3) Kept thread ID → duplicate copy IDs in other accounts.
    private(set) var twinsOf: [String: [String]] = [:]
    var setAsideThreads: [MailThread] = []
    var sentThreads: [MailThread] = []
    var isLoading = false
    var lastChecked: Date?
    /// Something that went wrong, shown at the top of the Inbox until you dismiss it.
    var problem: String?
    /// Accounts that couldn't be checked last time, and why.
    var accountProblems: [String: String] = [:]
    /// The archive or delete that's waiting its 5 seconds, so it can be undone.
    var pending: PendingMove?

    // (2.0) Writing
    /// The message being written, if the writing sheet is open.
    var composing: ComposeRequest?
    /// The message that's waiting its Undo Send seconds.
    var pendingSend: PhoneDraft?
    /// Drafts and messages that couldn't be sent, newest first.
    var drafts: [PhoneDraft] = []
    /// Goes up each time a message is sent, so an open conversation shows your reply.
    var sentCount = 0
    /// Cached messages for conversation views, keyed by "account|threadID".
    var messageCache: [String: [MailMessage]] = [:]

    // (3.0) Your day
    /// Today's and tomorrow's events, from your Google calendars.
    var events: [CalEvent] = []
    var eventsLoaded: Date?
    var calendarProblem: String?

    struct PendingMove: Identifiable {
        enum Kind: Equatable {
            case archive, complete, setAside, spam, trash, toInbox
            case file(labelID: String, name: String)     // (4.0)

            /// "Archived", "Moved to Receipts", for the Undo bar.
            var done: String {
                switch self {
                case .archive: return "Archived"
                case .complete: return "Completed"
                case .setAside: return "Set Aside"
                case .spam: return "Reported as Spam"
                case .trash: return "Deleted"
                case .toInbox: return "Moved to Inbox"
                case .file(_, let name): return "Moved to \(name)"
                }
            }
            var verb: String {
                switch self {
                case .archive: return "archive"
                case .complete: return "complete"
                case .setAside: return "set aside"
                case .spam: return "report as spam"
                case .trash: return "delete"
                case .toInbox: return "move to the Inbox"
                case .file(_, let name): return "move to \(name)"
                }
            }
        }
        let id = UUID()
        let thread: MailThread
        let kind: Kind
        let index: Int
        var wasInInbox = true
    }

    // (4.0) Folders and search
    /// Each account's folders, by account.
    var folders: [String: [MailFolder]] = [:]
    var folderProblems: [String: String] = [:]
    /// Conversations moved out of where they were on this iPhone (folder and search lists leave them out).
    private(set) var away: Set<String> = []

    static let badgeKey = "phoneBadge"
    static let signatureKey = "phoneSignature"
    static let undoSendKey = "phoneUndoSendSeconds"

    @ObservationIgnored private(set) var clients: [String: GoogleClient] = [:]     // (4.2) readable for the Calendar tab
    @ObservationIgnored private var imap: [String: IMAPService] = [:]
    /// Moved away on this iPhone; kept out of the list until the server agrees.
    @ObservationIgnored private var hidden: Set<String> = []
    @ObservationIgnored private var commitTask: Task<Void, Never>?
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var rerun = false
    /// People you've written to from this iPhone, newest first ("Name <address>" or just the address).
    @ObservationIgnored private var recentRecipients: [String] = UserDefaults.standard.stringArray(forKey: "phoneRecipients") ?? []

    init() {
        if let data = UserDefaults.standard.data(forKey: "phoneAccounts"),
           let saved = try? JSONDecoder().decode([Account].self, from: data) {
            accounts = saved
        }
        for a in accounts { connect(a) }
        let emails = Set(accounts.map(\.email))
        inbox = Self.loadSavedInbox().filter { emails.contains($0.account) }
        SummaryCache.shared.seed(inbox)
        drafts = Self.loadDrafts()
        // Start outbox and snooze managers
        PhoneOutgoing.shared.start(model: self)
        PhoneSnooze.shared.start(model: self)
        // Kick off a silent background refresh right after restoring the launch snapshot so fresh mail arrives sooner.
        if !accounts.isEmpty {
            Task { [weak self] in await self?.refresh() }
        }
    }

    // MARK: Accounts

    private func saveAccounts() {
        if let data = try? JSONEncoder().encode(accounts) { UserDefaults.standard.set(data, forKey: "phoneAccounts") }
    }

    private func connect(_ a: Account) {
        if let s = a.imap { imap[a.email] = IMAPService(email: a.email, settings: s) }
        else { clients[a.email] = GoogleClient(email: a.email) }
    }

    private var nextColor: String { pilotPalette[accounts.count % pilotPalette.count] }

    private func add(_ a: Account) {
        if let i = accounts.firstIndex(where: { $0.email == a.email }) {
            accounts[i].imap = a.imap
        } else {
            accounts.append(a)
        }
        connect(a)
    }

    /// Opens Google's sign-in page. Returns a problem to show, or nil if it worked (or you cancelled).
    func addGoogle() async -> String? {
        do {
            let tokens = try await GoogleAuth.shared.signIn()
            // Temporary client with empty email just to fetch profile; email comes from the token response.
            let temp = GoogleClient(email: "temp", accessToken: tokens.access_token, expiresIn: tokens.expires_in)
            let email = try await GmailAPI(client: temp).profile().emailAddress
            if let refresh = tokens.refresh_token {
                if !Keychain.save(refresh, for: email) {
                    problem = "Signed into \(email), but couldn't save credentials in Keychain. You may need to sign in again later."
                }
            }
            add(Account(email: email, colorHex: nextColor, includeInUnified: true))
            clients[email] = GoogleClient(email: email, accessToken: tokens.access_token, expiresIn: tokens.expires_in)
            await refresh()
            return nil
        } catch {
            if (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin { return nil }
            return error.localizedDescription
        }
    }

    /// Checks the address and app-specific password with iCloud, then adds it.
    func addICloud(email rawEmail: String, password rawPassword: String) async -> String? {
        let email = rawEmail.trimmingCharacters(in: .whitespaces).lowercased()
        let password = rawPassword.trimmingCharacters(in: .whitespaces)
        let settings = IMAPSettings.iCloud
        do {
            try await IMAPService.test(email: email, settings: settings, password: password)
            if !Keychain.save(password, for: IMAPSettings.keychainKey(email)) {
                problem = "Connected to \(email), but couldn't save the app-specific password in Keychain."
            }
            add(Account(email: email, colorHex: nextColor, includeInUnified: true, imap: settings))
            await refresh()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Takes an account off this iPhone only. Nothing changes on the server or on your Mac.
    func remove(_ email: String) {
        Keychain.delete(email)
        Keychain.delete(IMAPSettings.keychainKey(email))
        try? FileManager.default.removeItem(at: IMAPService.previewsURL(for: email))
        clients[email] = nil
        imap[email] = nil
        accounts.removeAll { $0.email == email }
        accountProblems[email] = nil
        inbox.removeAll { $0.account == email }
        setAsideThreads.removeAll { $0.account == email }
        sentThreads.removeAll { $0.account == email }
        saveInbox()
        updateBadge()
    }

    func mail(_ account: String) -> MailService? {
        if let s = imap[account] { return s }
        return clients[account].map { GmailAPI(client: $0) }
    }

    func color(_ account: String) -> Color {
        Color(hex: accounts.first { $0.email == account }?.colorHex ?? "#6C757D")
    }

    // MARK: Checking for mail

    /// Every Inbox at once. If a check is already running, one more follows it (so a new account is included).
    func refresh() async {
        if isLoading { rerun = true; return }
        isLoading = true
        repeat {
            rerun = false
            await loadInboxes()
        } while rerun
        isLoading = false
    }

    private func loadInboxes() async {
        var jobs: [(String, MailService)] = []
        for a in accounts { if let s = mail(a.email) { jobs.append((a.email, s)) } }
        guard !jobs.isEmpty else { inbox = []; return }

        // (8.5.2) Each account's job stores its own answer (see allAtOnce), to avoid a Swift bug in archived builds.
        let results: [AccountAnswer<[MailThread]>] = await allAtOnce(jobs) { job in
            let (email, svc) = job
            let result: Result<[MailThread], Error>
            do { result = .success(try await svc.threads(labelID: "INBOX", query: nil, max: 50)) } catch { result = .failure(error) }
            return AccountAnswer(email: email, result: result)
        }

        var fresh: [MailThread] = []
        var seen: Set<String> = []
        for answer in results {
            let email = answer.email, result = answer.result
            switch result {
            case .success(let threads):
                accountProblems[email] = nil
                fresh += threads
                seen.formUnion(threads.map(\.id))
            case .failure(let error):
                // Keep what we had for that account, and say why it couldn't be checked.
                accountProblems[email] = error.localizedDescription
                fresh += inbox.filter { $0.account == email }
            }
        }
        // The server has caught up with moves made here once they're gone from what it sends.
        hidden = hidden.filter { seen.contains($0) }
        let pendingID = pending?.thread.id
        let snoozedIDs = PhoneSnooze.shared.snoozedIDs
        let filtered = fresh
            .filter { !hidden.contains($0.id) && !snoozedIDs.contains($0.id) && $0.id != pendingID }
            .sorted { $0.date > $1.date }
        let collapsed = MailDedupe.collapse(filtered)
        twinsOf = collapsed.twins
        withAnimation {
            inbox = collapsed.kept
        }
        PhoneNotes.shared.process(collapsed.kept, model: self)
        lastChecked = Date()
        saveInbox()
        updateBadge()
        PhoneSpamFilter.shared.review(inbox, sentTo: sentToAddresses)
        PhoneCalm.shared.checkWaiting(inbox: inbox, setAside: setAsideThreads, sent: sentThreads)
        PhoneQuietTimesStatus.shared.refresh(self)
        Task { [weak self] in
            guard let self else { return }
            await self.loadSecondaryLists()
            await PhoneSpamFilter.shared.keepLearning(self)
        }
    }

    /// Loads Set Aside and recent Sent conversations in the background (for Set Aside, Waiting On, and SpamFilter).
    private func loadSecondaryLists() async {
        var jobs: [(String, MailService)] = []
        for a in accounts { if let s = mail(a.email) { jobs.append((a.email, s)) } }
        guard !jobs.isEmpty else { return }

        struct Secondary: Sendable { let setAside: [MailThread]; let sent: [MailThread] }
        let answers: [AccountAnswer<Secondary>] = await allAtOnce(jobs) { job in
            let (email, svc) = job
            let asideLabel = try? await svc.labelID(named: Config.setAsideLabelName)
            let aside = asideLabel != nil ? ((try? await svc.threads(labelID: asideLabel, query: nil, max: 50)) ?? []) : []
            let sent = (try? await svc.threads(labelID: "SENT", query: nil, max: 30)) ?? []
            return AccountAnswer(email: email, result: .success(Secondary(setAside: aside, sent: sent)))
        }
        var allAside: [MailThread] = []
        var allSent: [MailThread] = []
        for a in answers {
            if case .success(let sec) = a.result {
                allAside += sec.setAside
                allSent += sec.sent
            }
        }
        setAsideThreads = allAside.filter { !away.contains($0.id) }.sorted { $0.date > $1.date }
        sentThreads = allSent.sorted { $0.date > $1.date }
        PhoneCalm.shared.checkWaiting(inbox: inbox, setAside: setAsideThreads, sent: sentThreads)
    }

    // MARK: Archive, delete, move (4.0: from any folder or search too)

    func archive(_ t: MailThread) {
        PhoneSpamFilter.shared.learnHandled(t)
        PhoneTodos.shared.updateMeta(for: t.id, title: t.subject, from: t.from) { m in
            m.setAside = false; m.remindAt = nil
        }
        move(t, .archive)
    }
    func complete(_ t: MailThread) {
        PhoneSpamFilter.shared.learnHandled(t)
        PhoneTodos.shared.updateMeta(for: t.id, title: t.subject, from: t.from) { m in
            m.completed = true; m.completedAt = Date(); m.setAside = false; m.remindAt = nil
        }
        move(t, .complete)
    }
    func setAside(_ t: MailThread) {
        PhoneSpamFilter.shared.learnHandled(t)
        PhoneTodos.shared.updateMeta(for: t.id, title: t.subject, from: t.from) { m in
            m.setAside = true; m.remindAt = nil; m.completed = false
        }
        move(t, .setAside)
    }
    func spam(_ t: MailThread) {
        PhoneSpamFilter.shared.learn([t], spam: true)
        move(t, .spam)
    }
    func trash(_ t: MailThread) { move(t, .trash) }
    /// Files it in a folder (a label, on Gmail) and takes it out of the Inbox, like the Mac's Folder.
    func file(_ t: MailThread, into f: MailFolder) {
        guard let id = f.labelID else { archive(t); return }
        PhoneSpamFilter.shared.learnHandled(t)
        move(t, .file(labelID: id, name: f.name))
    }
    /// Back to the Inbox (also rescues it from Spam or the Trash).
    func moveToInbox(_ t: MailThread) {
        if t.labelIDs.contains("SPAM") || PhoneSpamFilter.shared.isSuspect(t) {
            PhoneSpamFilter.shared.notSpam(t)
        }
        PhoneTodos.shared.updateMeta(for: t.id, title: t.subject, from: t.from) { m in
            m.setAside = false; m.remindAt = nil; m.completed = false
        }
        move(t, .toInbox)
    }

    /// Whether it's been moved away on this iPhone (so folder and search lists leave it out).
    func isAway(_ t: MailThread) -> Bool { away.contains(t.id) }

    /// Hides a thread from the inbox and Calm Mail (used by snooze).
    func hideFromInbox(_ id: String) {
        hidden.insert(id)
        away.insert(id)
    }

    /// Reverses `hideFromInbox` when a snoozed thread returns or is undone.
    func unhideFromInbox(_ id: String) {
        hidden.remove(id)
        away.remove(id)
    }

    private func move(_ t: MailThread, _ kind: PendingMove.Kind) {
        flushPending()                                  // the one before goes through now
        let index = inbox.firstIndex { $0.id == t.id }
        let twinIDs = twinsOf[t.id] ?? []
        let allIDs = [t.id] + twinIDs
        withAnimation {
            if kind == .toInbox {
                for id in allIDs { hidden.remove(id); away.remove(id) }
                setAsideThreads.removeAll { allIDs.contains($0.id) }
            } else {
                for id in allIDs { hidden.insert(id); away.insert(id) }
                if let index { inbox.remove(at: index) }
                if kind == .setAside {
                    if !setAsideThreads.contains(where: { $0.id == t.id }) { setAsideThreads.insert(t, at: 0) }
                } else {
                    setAsideThreads.removeAll { allIDs.contains($0.id) }
                }
            }
            pending = PendingMove(thread: t, kind: kind, index: index ?? 0, wasInInbox: index != nil)
        }
        saveInbox()
        updateBadge()
        commitTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5), tolerance: .seconds(0.5))
            guard !Task.isCancelled else { return }
            self?.flushPending()
        }
    }

    /// Puts the last move back. Nothing reached the server yet.
    func undo() {
        commitTask?.cancel()
        commitTask = nil
        guard let p = pending else { return }
        let twinIDs = twinsOf[p.thread.id] ?? []
        let allIDs = [p.thread.id] + twinIDs
        withAnimation {
            pending = nil
            if p.kind == .toInbox {
                for id in allIDs { away.insert(id) }
            } else {
                for id in allIDs { hidden.remove(id); away.remove(id) }
                if p.wasInInbox && !inbox.contains(where: { $0.id == p.thread.id }) {
                    inbox.insert(p.thread, at: min(p.index, inbox.count))
                }
            }
        }
        saveInbox()
        updateBadge()
    }

    /// Sends the waiting move to the server now (also when the app goes to the background).
    func flushPending() {
        commitTask?.cancel()
        commitTask = nil
        guard let p = pending else { return }
        withAnimation { pending = nil }
        guard let svc = mail(p.thread.account) else { return }
        let t = p.thread
        let twinTargets: [(MailService, String)] = (twinsOf[t.id] ?? []).compactMap { key in
            let parts = key.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let s = mail(parts[0]) else { return nil }
            return (s, parts[1])
        }
        let allTargets: [(MailService, String)] = [(svc, t.threadID)] + twinTargets
        withBackgroundTime("Archive") { [weak self] in
            do {
                for (targetSvc, targetThreadID) in allTargets {
                    switch p.kind {
                    case .archive, .complete:
                        var rem = ["INBOX"]
                        if let asideID = try? await targetSvc.labelID(named: Config.setAsideLabelName) { rem.append(asideID) }
                        try await targetSvc.modify(targetThreadID, add: [], remove: rem)
                    case .setAside:
                        let asideID = try await targetSvc.labelID(named: Config.setAsideLabelName)
                        try await targetSvc.modify(targetThreadID, add: [asideID], remove: ["INBOX"])
                    case .spam:
                        try await targetSvc.modify(targetThreadID, add: ["SPAM"], remove: ["INBOX"])
                    case .trash:
                        try await targetSvc.trash(targetThreadID)
                    case .file(let id, _):
                        // Label IDs are per-account, so only apply the chosen label to the primary account; archive twins.
                        if targetThreadID == t.threadID && targetSvc.isGmail == svc.isGmail {
                            try await targetSvc.modify(targetThreadID, add: [id], remove: ["INBOX"])
                        } else {
                            try await targetSvc.modify(targetThreadID, add: [], remove: ["INBOX"])
                        }
                    case .toInbox:
                        var rem = targetSvc.isGmail ? ["SPAM", "TRASH"] : []
                        if let asideID = try? await targetSvc.labelID(named: Config.setAsideLabelName) { rem.append(asideID) }
                        try await targetSvc.modify(targetThreadID, add: ["INBOX"], remove: rem)
                    }
                }
                if p.kind == .toInbox {
                    await self?.refresh()
                }
                if let self {
                    UndoHistory.shared.record("\(p.kind.done) “\(t.subject)”") { [weak self] in
                        guard let self else { return false }
                        do {
                            for (targetSvc, targetThreadID) in allTargets {
                                switch p.kind {
                                case .trash:
                                    try await targetSvc.untrash(targetThreadID)
                                    if p.wasInInbox { try await targetSvc.modify(targetThreadID, add: ["INBOX"], remove: []) }
                                case .archive, .complete:
                                    if p.wasInInbox { try await targetSvc.modify(targetThreadID, add: ["INBOX"], remove: []) }
                                case .setAside:
                                    let asideID = try? await targetSvc.labelID(named: Config.setAsideLabelName)
                                    let rem = asideID.map { [$0] } ?? []
                                    try await targetSvc.modify(targetThreadID, add: p.wasInInbox ? ["INBOX"] : [], remove: rem)
                                case .spam:
                                    try await targetSvc.modify(targetThreadID, add: p.wasInInbox ? ["INBOX"] : [], remove: ["SPAM"])
                                case .file(let id, _):
                                    let rem = (targetThreadID == t.threadID && targetSvc.isGmail == svc.isGmail) ? [id] : []
                                    try await targetSvc.modify(targetThreadID, add: p.wasInInbox ? ["INBOX"] : [], remove: rem)
                                case .toInbox:
                                    try await targetSvc.modify(targetThreadID, add: [], remove: ["INBOX"])
                                }
                            }
                            withAnimation {
                                if p.kind == .toInbox {
                                    self.inbox.removeAll { $0.id == t.id }
                                } else {
                                    self.hidden.remove(t.id)
                                    self.away.remove(t.id)
                                    self.setAsideThreads.removeAll { $0.id == t.id }
                                    if p.wasInInbox && !self.inbox.contains(where: { $0.id == t.id }) {
                                        self.inbox.insert(t, at: min(p.index, self.inbox.count))
                                    }
                                }
                            }
                            self.saveInbox()
                            self.updateBadge()
                            return true
                        } catch {
                            return false
                        }
                    }
                }
            } catch {
                guard let self else { return }
                withAnimation {
                    if p.kind == .toInbox {
                        self.away.insert(t.id)
                    } else {
                        self.hidden.remove(t.id)
                        self.away.remove(t.id)
                        if p.wasInInbox && !self.inbox.contains(where: { $0.id == t.id }) {
                            self.inbox.insert(t, at: min(p.index, self.inbox.count))
                        }
                    }
                }
                self.problem = "Couldn't \(p.kind.verb) “\(t.subject)”. \(error.localizedDescription)"
                self.saveInbox()
                self.updateBadge()
            }
        }
    }

    // MARK: Calm Mail (4.1)

    /// Archives straight away, without the Undo bar (the Screener's Keep Out, for everything from that sender).
    func archiveQuietly(_ list: [MailThread]) {
        guard !list.isEmpty else { return }
        let ids = Set(list.map(\.id))
        hidden.formUnion(ids)
        away.formUnion(ids)
        withAnimation { inbox.removeAll { ids.contains($0.id) } }
        saveInbox()
        updateBadge()
        for t in list {
            guard let svc = mail(t.account) else { continue }
            withBackgroundTime("Archive") { try? await svc.modify(t.threadID, add: [], remove: ["INBOX"]) }
        }
    }

    /// People you've written to from this iPhone (so the Screener lets their replies through).
    var sentToAddresses: Set<String> {
        Set(recentRecipients.map { MIME.address($0).lowercased() })
    }

    /// Your calm Inbox: what the Inbox tab shows.
    var calmInbox: [MailThread] {
        PhoneCalm.shared.inbox(inbox, sentTo: sentToAddresses, myAccounts: Set(accounts.map(\.email)))
    }

    /// Plain self-sent notes (emails from your own addresses to yourself).
    var noteThreads: [MailThread] {
        PhoneCalm.shared.notes(inbox, myAccounts: Set(accounts.map(\.email)))
    }

    // MARK: Folders and search (4.0)

    /// Each account's folders (Gmail labels), loaded when you first open Mailboxes.
    func loadFolders(force: Bool = false) async {
        for a in accounts where force || folders[a.email] == nil {
            guard let svc = mail(a.email) else { continue }
            do {
                let list = try await svc.folders()
                // Inbox is already its own tab; Important is mostly noise.
                folders[a.email] = list.filter { $0.labelID != "IMPORTANT" }
                folderProblems[a.email] = nil
            } catch {
                folderProblems[a.email] = error.localizedDescription
            }
        }
    }

    /// The newest conversations in one folder.
    func threads(in f: MailFolder, max: Int) async throws -> [MailThread] {
        guard let svc = mail(f.account) else { throw APIError.notSignedIn(f.account) }
        return try await svc.threads(labelID: f.labelID, query: nil, max: max)
    }

    /// Searches all your mail, in every account at once. The same words as on the Mac
    /// (from:anna, has:attachment, before:2026/1/1, "exact words", OR, -leave out).
    func searchAll(_ text: String) async -> (found: [MailThread], problems: [String]) {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return ([], []) }
        let expr = SearchExpr.parse(q) ?? .word(q)
        var jobs: [(String, MailService)] = []
        for a in accounts { if let s = mail(a.email) { jobs.append((a.email, s)) } }
        // (8.5.2) Each account's job stores its own answer (see allAtOnce), to avoid a Swift bug in archived builds.
        let results: [AccountAnswer<[MailThread]>] = await allAtOnce(jobs) { job in
            let (email, svc) = job
            let result: Result<[MailThread], Error>
            do { result = .success(try await svc.search(expr, max: 40)) } catch { result = .failure(error) }
            return AccountAnswer(email: email, result: result)
        }
        var found: [MailThread] = [], problems: [String] = []
        for answer in results {
            let email = answer.email, r = answer.result
            switch r {
            case .success(let list): found += list
            case .failure(let e): problems.append("\(email): \(e.localizedDescription)")
            }
        }
        return (found.sorted { $0.date > $1.date }, problems)
    }

    func setUnread(_ t: MailThread, _ unread: Bool) {
        if let i = inbox.firstIndex(where: { $0.id == t.id }) { inbox[i].unread = unread }
        saveInbox()
        updateBadge()
        guard let svc = mail(t.account) else { return }
        Task { [weak self] in
            do {
                if unread { try await svc.modify(t.threadID, add: ["UNREAD"], remove: []) }
                else { try await svc.modify(t.threadID, add: [], remove: ["UNREAD"]) }
            } catch {
                self?.problem = "Couldn't mark “\(t.subject)” as \(unread ? "unread" : "read"). \(error.localizedDescription)"
            }
        }
    }

    // MARK: Your calendar (3.0)

    /// Today's and tomorrow's events from your Google accounts' calendars (the ones ticked in Google Calendar).
    func loadEvents() async {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: 2, to: start) else { return }
        var found: [CalEvent] = []
        var failed: [String] = []
        for a in accounts where !a.isIMAP {
            guard let client = clients[a.email] else { continue }
            let api = CalendarAPI(client: client)
            do {
                for list in try await api.calendars() where list.selected ?? true {
                    found += (try? await api.events(in: list, from: start, to: end)) ?? []
                }
            } catch {
                failed.append(a.email)
            }
        }
        // Merge Apple Calendar (EventKit) events if enabled on this iPhone.
        found += PhoneAppleCalendar.shared.events(from: start, to: end)
        // The same meeting can be on two of your calendars: show it once.
        var seen: Set<String> = []
        events = found.sorted { $0.start < $1.start }.filter { e in
            seen.insert("\(e.title.lowercased())|\(e.start.timeIntervalSince1970)|\(e.allDay)").inserted
        }
        calendarProblem = failed.isEmpty ? nil : "Couldn't check the calendar for \(failed.joined(separator: ", "))."
        eventsLoaded = Date()
    }

    // MARK: Reading

    func messages(_ t: MailThread) async throws -> [MailMessage] {
        guard let svc = mail(t.account) else { throw APIError.notSignedIn(t.account) }
        return try await svc.messages(threadID: t.threadID)
    }

    /// Pictures that are part of the email itself (not ones from the internet), by Content-ID.
    func inlineImages(_ m: MailMessage) async -> [String: Data] {
        guard !m.inline.isEmpty, let svc = mail(m.account) else { return [:] }
        var out: [String: Data] = [:]
        for (cid, info) in m.inline {
            if let data = try? await svc.attachment(messageID: info.messageID, attachmentID: info.attachmentID) { out[cid] = data }
        }
        return out
    }

    /// One attachment's contents (for forwarding).
    func attachmentData(_ a: AttachmentInfo, account: String) async -> Data? {
        guard let svc = mail(account) else { return nil }
        return try? await svc.attachment(messageID: a.messageID, attachmentID: a.attachmentID)
    }

    /// Downloads an attachment to a temporary file, for Quick Look (which can also share or save it).
    func download(_ a: AttachmentInfo, account: String) async -> URL? {
        guard let data = await attachmentData(a, account: account) else {
            problem = "Couldn't download \(a.filename)."
            return nil
        }
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("Attachments/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = a.filename.isEmpty ? "Attachment" : a.filename.replacingOccurrences(of: "/", with: "-")
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            return url
        } catch {
            problem = "Couldn't download \(a.filename). \(error.localizedDescription)"
            return nil
        }
    }

    // MARK: Writing (2.0)

    func compose(_ draft: PhoneDraft, forwarding: MailMessage? = nil) {
        flushSend()                                   // a message still in its Undo seconds goes now
        composing = ComposeRequest(draft: draft, forwardFrom: forwarding)
    }

    // MARK: Files shared to Pilot Mail (4.3)

    /// A file sent here from the share sheet (Pilot Mail in the row of apps): a new message with it attached.
    func composeWithFile(_ url: URL) {
        guard url.isFileURL, let from = accounts.first?.email else { return }
        let ok = url.startAccessingSecurityScopedResource()
        defer {
            if ok { url.stopAccessingSecurityScopedResource() }
            // iOS gave us our own copy in the Inbox folder. Once it's read, the copy isn't needed.
            if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) }
        }
        if composing != nil {
            problem = "Finish or cancel the message you're writing, then share \(url.lastPathComponent) again."
            return
        }
        guard let data = try? Data(contentsOf: url) else {
            problem = "Couldn't open \(url.lastPathComponent) to attach it."
            return
        }
        guard data.count <= 18 * 1024 * 1024 else {
            problem = "\(url.lastPathComponent) is too big to email. Gmail takes up to about 18 MB of attachments."
            return
        }
        var d = PhoneDraft(from: from)
        d.subject = url.deletingPathExtension().lastPathComponent
        d.attachments = [MIME.OutgoingAttachment(filename: url.lastPathComponent, data: data)]
        compose(d)
    }

    /// A new message from the first account (or the one you pick in the sheet).
    func composeNew() {
        guard let from = accounts.first?.email else { return }
        compose(PhoneDraft(from: from))
    }

    var undoSendSeconds: Int {
        let d = UserDefaults.standard
        return d.object(forKey: Self.undoSendKey) == nil ? 10 : d.integer(forKey: Self.undoSendKey)
    }

    /// Sends through the unified PhoneOutgoing delay queue if delay is on, or immediately when delay is 0.
    func send(_ d: PhoneDraft, archiveThread: String? = nil) {
        flushSend()
        let delay = PhoneOutgoing.shared.delaySeconds
        if delay > 0 {
            let sameAccount = d.threadAccount == d.from
            let raw = rawMessage(d)
            let threadID = sameAccount ? d.threadID : nil
            let scheduled = ScheduledSend(
                account: d.from, raw: raw, threadID: threadID,
                sendAt: Date().addingTimeInterval(TimeInterval(delay)),
                subject: d.subject, to: d.to, draft: d, attachments: d.attachments,
                archiveThread: archiveThread
            )
            if let item = try? AnyScheduledSend(scheduled) {
                PhoneOutgoing.shared.queue(item, showUndo: true)
                removeLocalDraftAfterSend(d)
                return
            }
        }
        deliverNow(d, archiveThread: archiveThread)
    }

    private func removeLocalDraftAfterSend(_ d: PhoneDraft) {
        if let i = drafts.firstIndex(where: { $0.id == d.id }) {
            let old = drafts.remove(at: i)
            saveDrafts()
            if let sid = old.serverDraftID ?? d.serverDraftID {
                Task { [weak self] in await self?.deleteServerDraft(sid, account: old.from) }
            }
        } else if let sid = d.serverDraftID {
            Task { [weak self] in await self?.deleteServerDraft(sid, account: d.from) }
        }
    }

    /// Takes back the message that's waiting, and opens it again to change it.
    func undoSend() {
        sendTask?.cancel()
        sendTask = nil
        guard let d = pendingSend else { return }
        withAnimation { pendingSend = nil }
        composing = ComposeRequest(draft: d)
    }

    /// Sends the waiting message now (also when the app goes to the background).
    func flushSend() {
        sendTask?.cancel()
        sendTask = nil
        if let d = pendingSend {
            withAnimation { pendingSend = nil }
            deliverNow(d, archiveThread: nil)
        }
        PhoneOutgoing.shared.flushOnBackground()
    }

    private func deliverNow(_ d: PhoneDraft, archiveThread: String?) {
        withBackgroundTime("Send") { [weak self] in await self?.deliver(d, archiveThread: archiveThread) }
    }

    private func deliver(_ d: PhoneDraft, archiveThread: String?) async {
        guard let svc = mail(d.from) else {
            keepUnsent(d, because: "\(d.from) isn't on this iPhone any more.")
            return
        }
        let sameAccount = d.threadAccount == d.from
        let raw = rawMessage(d)
        do {
            try await svc.send(raw: raw, threadID: sameAccount ? d.threadID : nil)
            noteSent(d, threadID: sameAccount ? d.threadID : nil)
            if let archiveThread { await archiveAfterSending(archiveThread) }
            if let i = drafts.firstIndex(where: { $0.id == d.id }) {
                let old = drafts.remove(at: i)
                saveDrafts()
                if let sid = old.serverDraftID ?? d.serverDraftID { await deleteServerDraft(sid, account: old.from) }
            } else if let sid = d.serverDraftID {
                await deleteServerDraft(sid, account: d.from)
            }
            try? await Task.sleep(for: .seconds(2), tolerance: .seconds(0.5))
            await refresh()
        } catch {
            keepUnsent(d, because: error.localizedDescription)
        }
    }

    /// Called when a message is sent (from PhoneOutgoing or immediate send).
    /// Updates contacts, Waiting On, clears cached messages, and bumps sentCount.
    func noteSent(_ d: PhoneDraft, threadID: String?) {
        rememberRecipients(d)
        if d.trackReply {
            let key = threadID.map { "\(d.from)|\($0)" }
            PhoneCalm.shared.trackAfterSending(account: d.from, subject: d.subject, threadKey: key)
        }
        if let t = threadID {
            let key = "\(d.from)|\(t)"
            messageCache[key] = nil
        }
        sentCount += 1
    }

    /// Archives a thread after a send or scheduled send goes out.
    func archiveAfterSending(_ key: String) async {
        let parts = key.split(separator: "|")
        guard parts.count == 2 else { return }
        let account = String(parts[0])
        let threadID = String(parts[1])
        guard !threadID.isEmpty, let svc = mail(account) else { return }
        hidden.insert(key)
        away.insert(key)
        withAnimation { inbox.removeAll { $0.id == key } }
        saveInbox()
        updateBadge()
        try? await svc.modify(threadID, add: [], remove: ["INBOX"])
    }

    private func keepUnsent(_ d: PhoneDraft, because reason: String) {
        var f = d
        f.failed = reason
        f.savedAt = Date()
        upsertDraft(f)
        let name = d.subject.isEmpty ? "your message" : "“\(d.subject)”"
        problem = "Couldn't send \(name). It's waiting in Drafts at the top of your Inbox: tap it to try again. \(reason)"
    }

    /// Resolves the signature text for a draft: chosen signature, else the account's default signature.
    func signatureText(for d: PhoneDraft) -> String? {
        let out = PhoneOutgoing.shared
        let sigID = d.signatureID ?? out.defaultSignatureID(for: d.from)
        if let text = out.signature(sigID)?.text.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        let legacy = UserDefaults.standard.string(forKey: Self.signatureKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return legacy.isEmpty ? nil : legacy
    }

    /// The message as it goes out: your writing, your signature, then the email you're replying to.
    func rawMessage(_ d: PhoneDraft) -> String {
        let sameAccount = d.threadAccount == d.from
        let signature = signatureText(for: d)
        return MIME.build(from: d.from, to: d.to, cc: d.cc, bcc: d.bcc, subject: d.subject,
                          body: d.finalBody(signature: signature), html: d.finalHTML(signature: signature),
                          inReplyTo: sameAccount ? d.inReplyTo : nil, references: sameAccount ? d.references : nil,
                          attachments: d.attachments)
    }

    // MARK: Drafts (2.0)

    /// Keeps a draft on this iPhone, and copies it to the account's Drafts folder so your Mac sees it too.
    func saveDraft(_ d: PhoneDraft) {
        var d = d
        d.savedAt = Date()
        d.failed = nil
        upsertDraft(d)
        guard let svc = mail(d.from) else { return }
        let raw = rawMessage(d)
        let threadID = d.threadAccount == d.from ? d.threadID : nil
        let existing = d.serverDraftID
        let id = d.id
        Task { [weak self] in
            do {
                let remote: RemoteDraft
                if let existing { remote = try await Self.updateServerDraft(svc, existing, raw: raw, threadID: threadID) }
                else { remote = try await Self.createServerDraft(svc, raw: raw, threadID: threadID) }
                guard let self, let i = self.drafts.firstIndex(where: { $0.id == id }) else { return }
                self.drafts[i].serverDraftID = remote.id
                self.saveDrafts()
            } catch {
                // It's still safe on this iPhone; the Mac just won't see it until it's saved again.
            }
        }
    }

    func deleteDraft(_ d: PhoneDraft) {
        let sid = drafts.first(where: { $0.id == d.id })?.serverDraftID ?? d.serverDraftID
        withAnimation { drafts.removeAll { $0.id == d.id } }
        saveDrafts()
        if let sid { Task { [weak self] in await self?.deleteServerDraft(sid, account: d.from) } }
    }

    private func upsertDraft(_ d: PhoneDraft) {
        var d = d
        if let i = drafts.firstIndex(where: { $0.id == d.id }) {
            if d.serverDraftID == nil { d.serverDraftID = drafts[i].serverDraftID }
            drafts.remove(at: i)
        }
        withAnimation { drafts.insert(d, at: 0) }
        saveDrafts()
    }

    private func deleteServerDraft(_ id: String, account: String) async {
        guard let svc = mail(account) else { return }
        if let g = svc as? GmailAPI { try? await g.deleteDraft(id) }
        else if let i = svc as? IMAPService { try? await i.deleteDraft(id) }
    }

    private static func createServerDraft(_ svc: MailService, raw: String, threadID: String?) async throws -> RemoteDraft {
        if let g = svc as? GmailAPI { return try await g.createDraft(raw: raw, threadID: threadID) }
        if let i = svc as? IMAPService { return try await i.createDraft(raw: raw, threadID: threadID) }
        throw MailError.server("This account can't keep drafts.")
    }

    private static func updateServerDraft(_ svc: MailService, _ id: String, raw: String, threadID: String?) async throws -> RemoteDraft {
        if let g = svc as? GmailAPI { return try await g.updateDraft(id, raw: raw, threadID: threadID) }
        if let i = svc as? IMAPService { return try await i.updateDraft(id, raw: raw, threadID: threadID) }
        throw MailError.server("This account can't keep drafts.")
    }

    // MARK: Who to write to (2.0)

    private func rememberRecipients(_ d: PhoneDraft) {
        let sent = PhoneDraft.splitAddresses([d.to, d.cc, d.bcc].joined(separator: ","))
        guard !sent.isEmpty else { return }
        let addresses = Set(sent.map { MIME.address($0).lowercased() })
        recentRecipients = sent + recentRecipients.filter { !addresses.contains(MIME.address($0).lowercased()) }
        if recentRecipients.count > 200 { recentRecipients = Array(recentRecipients.prefix(200)) }
        UserDefaults.standard.set(recentRecipients, forKey: "phoneRecipients")
    }

    /// Up to 4 people matching what you've typed: ones you've written to first, then people in your Inbox.
    func suggestions(for typed: String, excluding already: String) -> [String] {
        let q = typed.trimmingCharacters(in: .whitespaces).lowercased()
        guard q.count >= 2 else { return [] }
        let mine = Set(accounts.map { $0.email.lowercased() })
        var skip = Set(PhoneDraft.splitAddresses(already).map { MIME.address($0).lowercased() }).union(mine)
        var pool = recentRecipients
        for t in inbox where !t.lastFromMe && !t.fromAddress.isEmpty {
            let name = t.from.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if name.isEmpty || name.contains("@") { pool.append(t.fromAddress) }
            else if name.contains(",") { pool.append("\"\(name)\" <\(t.fromAddress)>") }
            else { pool.append("\(name) <\(t.fromAddress)>") }
        }
        var out: [String] = []
        for p in pool {
            let a = MIME.address(p).lowercased()
            guard !skip.contains(a), p.lowercased().contains(q) else { continue }
            skip.insert(a)
            out.append(p)
            if out.count == 4 { break }
        }
        return out
    }

    // MARK: Saved between launches

    private static var folder: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PilotMail", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var inboxFile: URL { folder.appendingPathComponent("phone-inbox.json") }
    private static var draftsFile: URL { folder.appendingPathComponent("phone-drafts.json") }

    private static func loadSavedInbox() -> [MailThread] {
        guard let data = try? Data(contentsOf: inboxFile) else { return [] }
        return (try? JSONDecoder().decode([MailThread].self, from: data)) ?? []
    }

    private func saveInbox() {
        if let data = try? JSONEncoder().encode(inbox) { try? data.write(to: Self.inboxFile, options: .atomic) }
    }

    private static func loadDrafts() -> [PhoneDraft] {
        guard let data = try? Data(contentsOf: draftsFile) else { return [] }
        return (try? JSONDecoder().decode([PhoneDraft].self, from: data)) ?? []
    }

    private func saveDrafts() {
        if let data = try? JSONEncoder().encode(drafts) {
            try? data.write(to: Self.draftsFile, options: [.atomic, .completeFileProtection])
        }
    }

    /// The number on the app icon: unread conversations in the Inbox, if you've turned it on.
    func updateBadge() {
        let n = UserDefaults.standard.bool(forKey: Self.badgeKey) ? calmInbox.filter(\.unread).count : 0   // (4.1) only the calm Inbox
        Task { try? await UNUserNotificationCenter.current().setBadgeCount(n) }
    }

    /// Asks iOS for a little time to finish (sending, archiving) if you leave the app straight away.
    private func withBackgroundTime(_ name: String, _ work: @escaping @MainActor () async -> Void) {
        let ticket = BackgroundTicket()
        // iOS calls this on the main thread if time runs out.
        ticket.id = UIApplication.shared.beginBackgroundTask(withName: name) { MainActor.assumeIsolated { ticket.end() } }
        Task { @MainActor in
            await work()
            ticket.end()
        }
    }
}

/// Holds iOS's "a little more time" ticket, so it's handed back exactly once.
final class BackgroundTicket: @unchecked Sendable {
    var id = UIBackgroundTaskIdentifier.invalid

    @MainActor func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
