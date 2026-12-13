import SwiftUI
import UIKit
import AuthenticationServices
import UserNotifications

// MARK: - The iPhone's mail model (iPhone 1.0 – 4.1)
//
// Core coordinator for the iOS app. Feature-specific logic lives in focused extensions:
// - PhoneModel+MailLoading.swift (inbox/secondary sync, folders, search, calendar, reading & attachments)
// - PhoneModel+Actions.swift     (archive, complete, setAside, spam, trash, file, moveToInbox, 5s undo)
// - PhoneModel+Drafts.swift      (compose, send, undoSend, drafts, recipient suggestions)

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
    var twinsOf: [String: [String]] = [:]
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
    var away: Set<String> = []

    static let badgeKey = "phoneBadge"
    static let signatureKey = "phoneSignature"
    static let undoSendKey = "phoneUndoSendSeconds"

    @ObservationIgnored var clients: [String: GoogleClient] = [:]     // (4.2) readable for the Calendar tab
    @ObservationIgnored var imap: [String: IMAPService] = [:]
    /// Moved away on this iPhone; kept out of the list until the server agrees.
    @ObservationIgnored var hidden: Set<String> = []
    @ObservationIgnored var commitTask: Task<Void, Never>?
    @ObservationIgnored var sendTask: Task<Void, Never>?
    @ObservationIgnored var rerun = false
    /// People you've written to from this iPhone, newest first ("Name <address>" or just the address).
    @ObservationIgnored var recentRecipients: [String] = UserDefaults.standard.stringArray(forKey: "phoneRecipients") ?? []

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

    func saveInbox() {
        if let data = try? JSONEncoder().encode(inbox) { try? data.write(to: Self.inboxFile, options: .atomic) }
    }

    private static func loadDrafts() -> [PhoneDraft] {
        guard let data = try? Data(contentsOf: draftsFile) else { return [] }
        return (try? JSONDecoder().decode([PhoneDraft].self, from: data)) ?? []
    }

    func saveDrafts() {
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
    func withBackgroundTime(_ name: String, _ work: @escaping @MainActor () async -> Void) {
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
