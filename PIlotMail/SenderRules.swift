import SwiftUI
import AppKit

// MARK: - Blocked and always-allowed senders (5.0)
//
// Blocked: their mail goes to Spam as it arrives. Always allowed: never treated as spam, and brought back
// from Spam if it lands there. Allowed wins when both match (say you block @shop.example but allow
// orders@shop.example). Entries are addresses ("name@example.com") or whole domains ("@example.com").
//
// For Google accounts the rules are also saved as real Gmail filters, so they work on your phone and at
// gmail.com even when Pilot Mail is closed. iCloud has no filters Pilot Mail can reach, so there Pilot Mail
// moves the mail itself each time it checks. Pilot Mail does this for Google accounts too, as a backup.

@MainActor @Observable
final class SenderRules {
    static let shared = SenderRules()
    private let d = UserDefaults.standard

    var blocked: [String] { didSet { d.set(blocked, forKey: "blockedSenders") } }
    var allowed: [String] { didSet { d.set(allowed, forKey: "allowedSenders") } }
    /// Also keep the rules as Gmail filters.
    var gmailFilters: Bool { didSet { d.set(gmailFilters, forKey: "gmailSenderFilters") } }
    /// Google accounts where Gmail wouldn't let a filter send mail to Spam: there, blocked mail skips the inbox instead.
    var spamFilterRefused: Set<String> { didSet { d.set(Array(spamFilterRefused), forKey: "spamFilterRefused") } }

    /// Google accounts that need signing in again before Pilot Mail may make filters.
    var needsSignIn: Set<String> = []
    var lastProblem: String?
    var syncing = false

    /// The Gmail filter Pilot Mail made for each rule, by "account|rule".
    @ObservationIgnored private var filterIDs: [String: String] { didSet { d.set(filterIDs, forKey: "senderFilterIDs") } }
    @ObservationIgnored private var moving: Set<String> = []
    @ObservationIgnored private var lastRescue = Date.distantPast
    @ObservationIgnored private var syncAgain = false

    private init() {
        blocked = d.stringArray(forKey: "blockedSenders") ?? []
        allowed = d.stringArray(forKey: "allowedSenders") ?? []
        gmailFilters = d.object(forKey: "gmailSenderFilters") as? Bool ?? true
        spamFilterRefused = Set(d.stringArray(forKey: "spamFilterRefused") ?? [])
        filterIDs = d.dictionary(forKey: "senderFilterIDs") as? [String: String] ?? [:]
    }

    // MARK: Matching

    /// Everyone has an address at these, so "block everyone at …" isn't offered for them.
    static let sharedDomains: Set<String> = [
        "gmail.com", "googlemail.com", "icloud.com", "me.com", "mac.com", "outlook.com", "hotmail.com", "live.com",
        "msn.com", "yahoo.com", "aol.com", "proton.me", "protonmail.com", "gmx.com", "mail.com", "comcast.net",
        "att.net", "verizon.net"
    ]

    /// "Name <a@b.com>", "a@b.com", "@b.com" or "b.com" → "a@b.com" or "@b.com". nil if it isn't one of those.
    static func normalize(_ s: String) -> String? {
        var t = MIME.address(s).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.contains("@") { t = "@" + t }
        guard !t.contains(" "), let at = t.lastIndex(of: "@") else { return nil }
        let domain = t[t.index(after: at)...]
        guard domain.contains("."), !domain.hasPrefix("."), !domain.hasSuffix(".") else { return nil }
        return t
    }

    static func domain(of address: String) -> String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let dom = String(address[address.index(after: at)...])
        return dom.isEmpty ? nil : dom
    }

    /// "@example.com" also covers its subdomains (news.example.com).
    static func matches(_ address: String, _ entry: String) -> Bool {
        if entry.hasPrefix("@") { return address.hasSuffix(entry) || address.hasSuffix("." + entry.dropFirst()) }
        return address == entry
    }

    func isAllowed(_ address: String) -> Bool {
        let a = address.lowercased()
        return !a.isEmpty && allowed.contains { Self.matches(a, $0) }
    }

    func isBlocked(_ address: String) -> Bool {
        let a = address.lowercased()
        guard !a.isEmpty, !isAllowed(a) else { return false }
        return blocked.contains { Self.matches(a, $0) }
    }

    /// The rule that blocks this address (for "Unblock"), if any.
    func blockRule(for address: String) -> String? {
        let a = address.lowercased()
        return blocked.first { Self.matches(a, $0) }
    }

    // MARK: Changing the lists

    /// Asks first, with a plain macOS alert a moment after the click (never a sheet from inside a list).
    func confirmBlock(_ entry: String, model: AppModel) {
        guard let e = Self.normalize(entry) else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let alert = NSAlert()
            alert.messageText = e.hasPrefix("@") ? "Block everyone at \(e.dropFirst())?" : "Block \(e)?"
            alert.informativeText = "Their mail goes to Spam from now on, and so does what's in your inbox from them now. Nothing is deleted. You can undo this in Settings → Blocked & Allowed."
            alert.addButton(withTitle: "Block")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { self.block(e, model: model) }
        }
    }

    /// Returns false if it isn't an address or @domain.
    @discardableResult
    func block(_ entry: String, model: AppModel) -> Bool {
        guard let e = Self.normalize(entry) else { return false }
        allowed.removeAll { $0 == e }
        if !blocked.contains(e) { blocked.append(e) }
        sweepInbox(model)
        Task { @MainActor in await syncFilters(model) }
        return true
    }

    func unblock(_ entry: String, model: AppModel) {
        blocked.removeAll { $0 == entry }
        Task { await syncFilters(model) }
    }

    @discardableResult
    func allow(_ entry: String, model: AppModel) -> Bool {
        guard let e = Self.normalize(entry) else { return false }
        blocked.removeAll { $0 == e }
        if !allowed.contains(e) { allowed.append(e) }
        Task {
            await rescueAllowed(model, force: true)
            await syncFilters(model)
        }
        return true
    }

    func stopAllowing(_ entry: String, model: AppModel) {
        allowed.removeAll { $0 == entry }
        Task { await syncFilters(model) }
    }

    // MARK: Acting on mail

    /// Takes blocked senders' mail out of a freshly loaded inbox and sends it to Spam. Returns the rest.
    /// Conversations where you wrote last are left alone.
    func screen(_ threads: [MailThread], model: AppModel) -> [MailThread] {
        guard !blocked.isEmpty else { return threads }
        var keep: [MailThread] = [], out: [MailThread] = []
        for t in threads {
            if !t.lastFromMe && isBlocked(t.fromAddress) { out.append(t) } else { keep.append(t) }
        }
        if !out.isEmpty { toSpam(out, model: model) }
        return keep
    }

    /// Right after blocking: what's already in the inbox from them.
    private func sweepInbox(_ model: AppModel) {
        let out = model.inboxThreads.filter { !$0.lastFromMe && isBlocked($0.fromAddress) }
        guard !out.isEmpty else { return }
        let ids = Set(out.map(\.id))
        model.inboxThreads.removeAll { ids.contains($0.id) }
        CalmMail.shared.updateDelivery(model, notify: false)
        toSpam(out, model: model)
    }

    private func toSpam(_ threads: [MailThread], model: AppModel) {
        let todo = threads.filter { !moving.contains($0.id) }
        guard !todo.isEmpty else { return }
        for t in todo { moving.insert(t.id) }
        Task {
            for t in todo {
                try? await model.mail(t.account)?.modify(t.threadID, add: ["SPAM"], remove: ["INBOX"])
                moving.remove(t.id)
            }
        }
    }

    /// Brings always-allowed senders' mail back from Spam. At most every 10 minutes, unless `force`.
    func rescueAllowed(_ model: AppModel, force: Bool = false) async {
        guard !allowed.isEmpty, force || Date().timeIntervalSince(lastRescue) > 600 else { return }
        lastRescue = Date()
        for a in model.accounts {
            guard let svc = model.mail(a.email),
                  let spam = try? await svc.threads(labelID: "SPAM", query: nil, max: 50) else { continue }
            for t in spam where isAllowed(t.fromAddress) {
                do {
                    try await svc.modify(t.threadID, add: ["INBOX"], remove: ["SPAM"])
                    if !model.inboxThreads.contains(where: { $0.id == t.id }) { model.inboxThreads.append(t) }
                } catch {}
            }
        }
    }

    // MARK: Gmail filters

    /// What each Google account should have: one filter per rule. A rule's key changes when its details do
    /// (say you allow someone inside a domain you blocked), so the old filter is replaced.
    private func wantedFilters(spamOK: Bool) -> [String: GmailFilter] {
        var out: [String: GmailFilter] = [:]
        for e in blocked {
            // Allowed addresses (not domains) inside a blocked domain are left out of that domain's filter.
            // Only check non-domain allowed entries (addresses) against the blocked entry.
            let except = allowed.filter { !$0.hasPrefix("@") && Self.matches($0, e) }
            let action = spamOK ? GmailFilter.Action(addLabelIds: ["SPAM"], removeLabelIds: ["INBOX"])
                                : GmailFilter.Action(addLabelIds: nil, removeLabelIds: ["INBOX", "UNREAD"])
            let negated = except.isEmpty ? nil : "from:(\(except.joined(separator: " OR ")))"
            let key = "block|\(e)|\(spamOK ? "spam" : "skip")|\(except.joined(separator: ","))"
            out[key] = GmailFilter(criteria: .init(from: e, negatedQuery: negated), action: action)
        }
        for e in allowed {
            out["allow|\(e)"] = GmailFilter(criteria: .init(from: e, negatedQuery: nil),
                                            action: .init(addLabelIds: nil, removeLabelIds: ["SPAM"]))
        }
        return out
    }

    /// Makes Gmail match the lists: new filters for new rules, old ones removed. With the setting off,
    /// it removes every filter Pilot Mail made.
    func syncFilters(_ model: AppModel) async {
        guard !syncing else { syncAgain = true; return }
        syncing = true
        defer { syncing = false }
        repeat {
            syncAgain = false
            lastProblem = nil
            for a in model.accounts where !a.isIMAP {
                guard let client = model.clients[a.email] else { continue }
                await sync(account: a.email, api: GmailAPI(client: client))
            }
        } while syncAgain
    }

    private func sync(account: String, api: GmailAPI) async {
        let wanted = gmailFilters ? wantedFilters(spamOK: !spamFilterRefused.contains(account)) : [:]
        let prefix = account + "|"
        for (k, id) in filterIDs where k.hasPrefix(prefix) && wanted[String(k.dropFirst(prefix.count))] == nil {
            do { try await api.deleteFilter(id); filterIDs[k] = nil }
            catch {
                if Self.status(error) == 404 { filterIDs[k] = nil }      // already removed at gmail.com
                else if stop(error, account) { return }
            }
        }
        for (k, filter) in wanted where filterIDs[prefix + k] == nil {
            do { filterIDs[prefix + k] = try await api.createFilter(filter) }
            catch {
                if Self.status(error) == 400, k.hasPrefix("block|"), !spamFilterRefused.contains(account) {
                    // Gmail wouldn't let a filter send mail to Spam: blocked mail skips the inbox instead.
                    spamFilterRefused.insert(account)
                    syncAgain = true
                    return
                }
                if stop(error, account) { return }
            }
        }
        needsSignIn.remove(account)
    }

    /// True when this account can't go on: it needs the new permission (Google answers 403).
    private func stop(_ error: Error, _ account: String) -> Bool {
        if Self.status(error) == 403 { needsSignIn.insert(account); return true }
        lastProblem = "\(account): \(error.localizedDescription)"
        return false
    }

    static func status(_ error: Error) -> Int? {
        if case APIError.http(let code, _) = error { return code }
        return nil
    }

    /// Signs in again (pick the same account), so Pilot Mail gets permission to make filters.
    func signInAgain(_ model: AppModel) async {
        await model.addAccount()
        needsSignIn = []
        await syncFilters(model)
    }
}

/// A Gmail filter, as Google's settings.filters API wants it.
struct GmailFilter: Encodable, Sendable {
    struct Criteria: Encodable, Sendable { let from: String; let negatedQuery: String? }
    struct Action: Encodable, Sendable { let addLabelIds: [String]?; let removeLabelIds: [String]? }
    let criteria: Criteria
    let action: Action
}

private struct FilterRef: Decodable { let id: String }

extension GmailAPI {
    private static let filtersURL = "https://gmail.googleapis.com/gmail/v1/users/me/settings/filters"

    func createFilter(_ f: GmailFilter) async throws -> String {
        let data = try await client.request("POST", Self.filtersURL, body: try JSONEncoder().encode(f))
        return try JSONDecoder().decode(FilterRef.self, from: data).id
    }

    func deleteFilter(_ id: String) async throws {
        _ = try await client.request("DELETE", "\(Self.filtersURL)/\(id)")
    }
}

// MARK: - Menus

/// "Block" and "Always allow" for a conversation's sender: the right-click menu, and the hand button
/// above an open conversation.
struct SenderRuleItems: View {
    @Environment(AppModel.self) private var model
    @State private var rules = SenderRules.shared
    let sender: String

    var body: some View {
        if !sender.isEmpty {
            let domain = SenderRules.domain(of: sender) ?? ""
            if !rules.isAllowed(sender), let rule = rules.blockRule(for: sender) {
                Button(rule.hasPrefix("@") ? "Unblock Everyone at \(rule.dropFirst())" : "Unblock \(sender)") {
                    rules.unblock(rule, model: model)
                }
            } else {
                Button("Block \(sender)…") { rules.confirmBlock(sender, model: model) }
                if !domain.isEmpty && !SenderRules.sharedDomains.contains(domain) {
                    Button("Block Everyone at \(domain)…") { rules.confirmBlock("@" + domain, model: model) }
                }
            }
            if rules.allowed.contains(sender) {
                Button("Stop Always Allowing \(sender)") { rules.stopAllowing(sender, model: model) }
            } else {
                Button("Always Allow \(sender)") { rules.allow(sender, model: model) }
            }
        }
    }
}

// MARK: - Settings → Blocked & Allowed

struct SenderRulesSettings: View {
    @Environment(AppModel.self) private var model
    @State private var rules = SenderRules.shared
    @State private var newBlocked = ""
    @State private var newAllowed = ""
    @State private var note: String?

    var body: some View {
        @Bindable var rules = rules
        Form {
            Section("Blocked") {
                Text("Mail from these senders goes to Spam as it arrives. Type an address, or @ and a domain (like @deals.example) to block everyone there.")
                    .font(.caption).foregroundStyle(.secondary)
                adder($newBlocked) { rules.block($0, model: model) }
                if rules.blocked.isEmpty { Text("No one is blocked.").foregroundStyle(.secondary) }
                ForEach(rules.blocked, id: \.self) { e in
                    row(e, symbol: "hand.raised.fill", tint: .red) { rules.unblock(e, model: model) }
                }
            }
            Section("Always allowed") {
                Text("Never treated as spam. If one of these ends up in Spam anyway, Pilot Mail moves it back to your inbox. Good for your doctor, school, job or bank.")
                    .font(.caption).foregroundStyle(.secondary)
                adder($newAllowed) { rules.allow($0, model: model) }
                if rules.allowed.isEmpty { Text("No one yet.").foregroundStyle(.secondary) }
                ForEach(rules.allowed, id: \.self) { e in
                    row(e, symbol: "checkmark.shield.fill", tint: .green) { rules.stopAllowing(e, model: model) }
                }
            }
            if let note { Text(note).font(.caption).foregroundStyle(.orange) }
            MutedSection()
            SpamFilterSection()
            LinkGuardSection()
            Section("Gmail") {
                Toggle("Also save these as Gmail filters", isOn: $rules.gmailFilters)
                    .onChange(of: rules.gmailFilters) { Task { await rules.syncFilters(model) } }
                Text("Then they work on your phone and at gmail.com too, even when Pilot Mail is closed. Turning this off removes the filters Pilot Mail made. For iCloud, Pilot Mail moves the mail itself each time it checks.")
                    .font(.caption).foregroundStyle(.secondary)
                if rules.gmailFilters {
                    ForEach(model.accounts.filter { !$0.isIMAP }) { a in
                        HStack {
                            Text(a.email)
                            Spacer()
                            if rules.needsSignIn.contains(a.email) {
                                Text("Needs your permission").foregroundStyle(.orange)
                                Button("Sign In Again…") { Task { await rules.signInAgain(model) } }
                            } else if rules.syncing {
                                ProgressView().controlSize(.small)
                            } else if rules.spamFilterRefused.contains(a.email) {
                                Text("Blocked mail skips the inbox").foregroundStyle(.secondary)
                                    .help("Gmail doesn't let filters send mail to Spam here, so blocked mail is archived and marked read instead.")
                            } else {
                                Text("Up to date").foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !rules.needsSignIn.isEmpty {
                        Text("Pilot Mail needs one more Gmail permission (managing filters). Click Sign In Again and pick the same account. Blocking still works in Pilot Mail meanwhile.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if let p = rules.lastProblem { Text(p).font(.caption).foregroundStyle(.orange) }
                }
            }
        }
        .formStyle(.grouped)
        .task { await rules.syncFilters(model) }
    }

    private func adder(_ text: Binding<String>, add: @escaping (String) -> Bool) -> some View {
        HStack {
            TextField("", text: text, prompt: Text("name@example.com or @example.com"))
                .textFieldStyle(.roundedBorder)
                .onSubmit { submit(text, add) }
            Button("Add") { submit(text, add) }
                .disabled(text.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }

    private func submit(_ text: Binding<String>, _ add: (String) -> Bool) {
        if add(text.wrappedValue) { text.wrappedValue = ""; note = nil }
        else { note = "“\(text.wrappedValue)” isn't an email address or an @domain." }
    }

    private func row(_ entry: String, symbol: String, tint: Color, remove: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: symbol).foregroundStyle(tint)
            Text(entry.hasPrefix("@") ? "Everyone at \(entry.dropFirst())" : entry)
            Spacer()
            Button("Remove", action: remove).controlSize(.small)
        }
    }
}

// MARK: - Visual Rule Builder (7.9)

/// A condition in a visual rule.
enum RuleConditionType: String, CaseIterable, Identifiable, Sendable, Codable {
    case from = "From"
    case to = "To"
    case subject = "Subject"
    case body = "Body contains"
    case hasAttachment = "Has attachment"
    case isUnread = "Is unread"
    case isImportant = "Is important"
    case mailingList = "Mailing list"
    case size = "Size"
    case dateReceived = "Date received"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .from: return "person.fill"
        case .to: return "arrow.right.circle.fill"
        case .subject: return "text.bubble.fill"
        case .body: return "doc.text.fill"
        case .hasAttachment: return "paperclip"
        case .isUnread: return "envelope.badge.fill"
        case .isImportant: return "flag.fill"
        case .mailingList: return "list.bullet"
        case .size: return "doc.on.doc.fill"
        case .dateReceived: return "calendar"
        }
    }

    var supportsText: Bool {
        switch self {
        case .from, .to, .subject, .body, .mailingList, .size, .dateReceived: return true
        case .hasAttachment, .isUnread, .isImportant: return false
        }
    }

    var textPlaceholder: String {
        switch self {
        case .from: return "sender or @domain"
        case .to: return "recipient or account"
        case .subject: return "subject text"
        case .body: return "snippet or body words"
        case .mailingList: return "optional list filter"
        case .size: return "min messages (e.g. 5)"
        case .dateReceived: return "within days (e.g. 7)"
        default: return ""
        }
    }

    var supportsDomain: Bool { self == .from || self == .to }
}

/// An action in a visual rule.
enum RuleActionType: String, CaseIterable, Identifiable, Sendable, Codable {
    case block = "Block (send to Spam)"
    case allow = "Always allow"
    case label = "Add label"
    case moveToFolder = "Move to folder"
    case markRead = "Mark as read"
    case markImportant = "Mark important"
    case archive = "Archive"
    case delete = "Delete"
    case forward = "Forward to"
    case notify = "Notify"

    var id: String { rawValue }

    var systemImage: String {
        switch self {
        case .block: return "hand.raised.fill"
        case .allow: return "checkmark.shield.fill"
        case .label: return "tag.fill"
        case .moveToFolder: return "folder.fill"
        case .markRead: return "envelope.open.fill"
        case .markImportant: return "flag.fill"
        case .archive: return "archivebox.fill"
        case .delete: return "trash.fill"
        case .forward: return "arrow.right.circle.fill"
        case .notify: return "bell.fill"
        }
    }

    var tint: Color {
        switch self {
        case .block: return .red
        case .allow: return .green
        case .label: return .blue
        case .moveToFolder: return .purple
        case .markRead: return .gray
        case .markImportant: return .orange
        case .archive: return .brown
        case .delete: return .red
        case .forward: return .cyan
        case .notify: return .yellow
        }
    }
}

/// Logical operator for combining conditions.
enum RuleLogic: String, CaseIterable, Identifiable, Sendable, Codable {
    case and = "AND"
    case or = "OR"

    var id: String { rawValue }
}

/// A single condition in a rule.
struct VisualRuleCondition: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    var type: RuleConditionType
    var text: String
    var negate: Bool

    init(id: UUID = UUID(), type: RuleConditionType, text: String = "", negate: Bool = false) {
        self.id = id
        self.type = type
        self.text = text
        self.negate = negate
    }
}

/// A single action in a rule.
struct VisualRuleAction: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    var type: RuleActionType
    var text: String

    init(id: UUID = UUID(), type: RuleActionType, text: String = "") {
        self.id = id
        self.type = type
        self.text = text
    }
}

/// A complete visual rule.
struct VisualRule: Identifiable, Hashable, Sendable, Codable {
    let id: UUID
    var name: String
    var conditions: [VisualRuleCondition]
    var logic: RuleLogic
    var actions: [VisualRuleAction]
    var applyToSenderRules: Bool
    var applyToScreener: Bool

    init(id: UUID = UUID(),
         name: String = "New Rule",
         conditions: [VisualRuleCondition] = [],
         logic: RuleLogic = .and,
         actions: [VisualRuleAction] = [],
         applyToSenderRules: Bool = true,
         applyToScreener: Bool = false) {
        self.id = id
        self.name = name
        self.conditions = conditions
        self.logic = logic
        self.actions = actions
        self.applyToSenderRules = applyToSenderRules
        self.applyToScreener = applyToScreener
    }
}

/// Settings for the Visual Rule Builder.
@MainActor
@Observable
final class VisualRuleBuilderStore: Sendable {
    static let shared = VisualRuleBuilderStore()
    private static let key = "visualRules"
    private static let autoRunKey = "visualRulesAutoRun"

    var rules: [VisualRule] = [] {
        didSet { save() }
    }
    var autoRun: Bool = UserDefaults.standard.object(forKey: autoRunKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoRun, forKey: Self.autoRunKey) }
    }
    private(set) var lastMatchedCount = 0
    @ObservationIgnored private var notifiedIDs: Set<String> = []

    private init() {
        self.rules = Self.load()
    }

    private static func load() -> [VisualRule] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([VisualRule].self, from: data) else {
            return []
        }
        return list
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rules) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }

    func add(_ rule: VisualRule) {
        rules.append(rule)
    }

    func remove(_ rule: VisualRule) {
        rules.removeAll { $0.id == rule.id }
    }

    func move(fromOffsets: IndexSet, toOffset: Int) {
        rules.move(fromOffsets: fromOffsets, toOffset: toOffset)
    }

    // MARK: Rule evaluation & execution

    func matches(_ thread: MailThread, rule: VisualRule, model: AppModel) -> Bool {
        guard !rule.conditions.isEmpty, !rule.actions.isEmpty else { return false }
        let results = rule.conditions.map { conditionMatches(thread, condition: $0, model: model) }
        return rule.logic == .and ? results.allSatisfy { $0 } : results.contains { $0 }
    }

    func conditionMatches(_ thread: MailThread, condition: VisualRuleCondition, model: AppModel) -> Bool {
        let negate = condition.negate
        let text = condition.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let result: Bool
        switch condition.type {
        case .from:
            guard !text.isEmpty else { return false }
            if text.hasPrefix("@") {
                result = SenderRules.matches(thread.fromAddress.lowercased(), text)
            } else {
                result = thread.fromAddress.lowercased().contains(text) || thread.from.lowercased().contains(text)
            }
        case .to:
            guard !text.isEmpty else { return false }
            result = thread.account.lowercased().contains(text)
                || thread.participants.contains { $0.lowercased().contains(text) }
        case .subject:
            guard !text.isEmpty else { return false }
            result = thread.subject.lowercased().contains(text)
        case .body:
            guard !text.isEmpty else { return false }
            if thread.snippet.lowercased().contains(text) {
                result = true
            } else if let cached = model.messageCache[thread.id] {
                result = cached.contains { MIME.plainText($0.html).lowercased().contains(text) }
            } else {
                result = false
            }
        case .hasAttachment:
            if let cached = model.messageCache[thread.id] {
                result = cached.contains { !$0.attachments.isEmpty }
            } else {
                result = thread.labelIDs.contains("HAS_ATTACHMENT")
                    || thread.snippet.lowercased().contains("attachment")
                    || thread.snippet.lowercased().contains("attached")
            }
        case .isUnread:
            result = thread.unread
        case .isImportant:
            result = thread.labelIDs.contains("IMPORTANT") || thread.labelIDs.contains("STARRED")
        case .mailingList:
            let isList = !thread.unsubscribe.isEmpty || thread.labelIDs.contains("CATEGORY_PROMOTIONS")
            if text.isEmpty {
                result = isList
            } else {
                result = isList && (thread.fromAddress.lowercased().contains(text) || thread.from.lowercased().contains(text) || thread.subject.lowercased().contains(text))
            }
        case .size:
            let minMessages = Int(text) ?? 2
            result = thread.messageCount >= max(1, minMessages)
        case .dateReceived:
            let days = Double(text) ?? 7
            result = Date().timeIntervalSince(thread.date) <= max(0, days) * 86_400
        }

        return negate ? !result : result
    }

    /// Evaluates enabled visual rules against incoming inbox threads, executes matching actions,
    /// and returns the threads that should remain in the inbox.
    func screen(_ threads: [MailThread], model: AppModel, force: Bool = false) -> [MailThread] {
        guard (autoRun || force), !rules.isEmpty else { return threads }
        let senderRules = SenderRules.shared
        let screener = Screener.shared
        var kept: [MailThread] = []
        var matched = 0

        for var thread in threads {
            var removeFromInbox = false
            var matchedThisThread = false

            for rule in rules {
                guard matches(thread, rule: rule, model: model) else { continue }
                matchedThisThread = true

                for action in rule.actions {
                    switch action.type {
                    case .block:
                        let entry = SenderRules.normalize(thread.fromAddress.isEmpty ? MIME.address(thread.from) : thread.fromAddress)
                        if let entry {
                            if rule.applyToSenderRules { senderRules.block(entry, model: model) }
                            if rule.applyToScreener { screener.keepOut(entry, model: model) }
                        }
                        if !rule.applyToSenderRules && !rule.applyToScreener {
                            Task { await Self.modify(thread, model: model, add: ["SPAM"], remove: ["INBOX"]) }
                        }
                        removeFromInbox = true

                    case .allow:
                        let entry = SenderRules.normalize(thread.fromAddress.isEmpty ? MIME.address(thread.from) : thread.fromAddress)
                        if let entry {
                            if rule.applyToSenderRules { senderRules.allow(entry, model: model) }
                            if rule.applyToScreener { screener.admit(entry) }
                        }

                    case .archive:
                        removeFromInbox = true
                        Task { await Self.modify(thread, model: model, add: [], remove: ["INBOX"]) }

                    case .delete:
                        removeFromInbox = true
                        Task {
                            if let svc = model.mail(thread.account) {
                                try? await svc.trash(thread.threadID)
                            }
                        }

                    case .markRead:
                        if thread.unread {
                            thread.unread = false
                            Task { await Self.modify(thread, model: model, add: [], remove: ["UNREAD"]) }
                        }

                    case .markImportant:
                        if !thread.labelIDs.contains("STARRED") {
                            Task { await Self.modify(thread, model: model, add: ["STARRED"], remove: []) }
                        }

                    case .label:
                        let name = action.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !name.isEmpty {
                            Task { await Self.addNamedLabel(name, to: thread, removeInbox: false, model: model) }
                        }

                    case .moveToFolder:
                        let name = action.text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !name.isEmpty {
                            removeFromInbox = true
                            Task { await Self.addNamedLabel(name, to: thread, removeInbox: true, model: model) }
                        }

                    case .notify:
                        if thread.unread && !notifiedIDs.contains(thread.id) {
                            notifiedIDs.insert(thread.id)
                            if notifiedIDs.count > 1000 { notifiedIDs.removeAll(keepingCapacity: true) }
                            Notifier.now(title: thread.from.isEmpty ? thread.fromAddress : thread.from,
                                         body: thread.subject, level: .normal, group: .mail)
                        }

                    case .forward:
                        break
                    }
                }
            }

            if matchedThisThread { matched += 1 }
            if !removeFromInbox { kept.append(thread) }
        }

        if force || matched > 0 { lastMatchedCount = matched }
        return kept
    }

    /// Runs all visual rules across the current inbox immediately.
    func applyNow(model: AppModel) {
        model.inboxThreads = screen(model.inboxThreads, model: model, force: true)
    }

    private static func modify(_ thread: MailThread, model: AppModel, add: [String], remove: [String]) async {
        guard let svc = model.mail(thread.account) else { return }
        try? await svc.modify(thread.threadID, add: add, remove: remove)
    }

    private static func addNamedLabel(_ name: String, to thread: MailThread, removeInbox: Bool, model: AppModel) async {
        guard let svc = model.mail(thread.account),
              let labelID = try? await svc.labelID(named: name) else { return }
        try? await svc.modify(thread.threadID, add: [labelID], remove: removeInbox ? ["INBOX"] : [])
    }
}

/// Visual Rule Builder Settings View.
struct VisualRuleBuilderSettings: View {
    @Environment(AppModel.self) private var model
    @State private var store = VisualRuleBuilderStore.shared
    @State private var selectedRuleID: UUID?
    @State private var editingRule: VisualRule?
    @State private var showEditor = false

    private var selectedRule: VisualRule? {
        store.rules.first { $0.id == selectedRuleID }
    }

    var body: some View {
        Form {
            Section {
                HStack(alignment: .top, spacing: 16) {
                    // Left panel: Rule list
                    VStack(alignment: .leading, spacing: 12) {
                        List(selection: $selectedRuleID) {
                            ForEach(store.rules) { rule in
                                HStack {
                                    Image(systemName: rule.applyToSenderRules ? "hand.raised.fill" : "person.crop.circle.badge.checkmark")
                                        .foregroundStyle(rule.applyToSenderRules ? .red : .orange)
                                    VStack(alignment: .leading) {
                                        Text(rule.name.isEmpty ? "Unnamed Rule" : rule.name)
                                        Text(summary(for: rule))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                .tag(rule.id)
                            }
                            .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                        }
                        .frame(minWidth: 280, maxWidth: 280, minHeight: 300, maxHeight: 300, alignment: .top)

                        HStack {
                            Button {
                                let r = VisualRule(name: "New Rule \(store.rules.count + 1)")
                                store.add(r)
                                selectedRuleID = r.id
                                editingRule = r
                                showEditor = true
                            } label: { Image(systemName: "plus") }
                            Button {
                                if let id = selectedRuleID,
                                   let rule = store.rules.first(where: { $0.id == id }) {
                                    store.remove(rule)
                                    selectedRuleID = nil
                                }
                            } label: { Image(systemName: "minus") }
                                .disabled(selectedRuleID == nil)
                            Button {
                                if let rule = selectedRule {
                                    editingRule = rule
                                    showEditor = true
                                }
                            } label: { Image(systemName: "pencil") }
                                .disabled(selectedRule == nil)
                        }
                        .buttonStyle(.borderless)
                    }
                    .frame(width: 280)

                    // Right panel: Preview
                    Group {
                        if let rule = selectedRule {
                            RulePreviewView(rule: rule)
                        } else {
                            ContentUnavailableView("Select a rule", systemImage: "slider.horizontal.3", description: Text("Create or select a rule to see its preview"))
                        }
                    }
                    .frame(minWidth: 300, maxWidth: .infinity, minHeight: 300)
                }
            } header: {
                Text("Rules")
            } footer: {
                Text("Drag to reorder. Rules are evaluated top to bottom. Each rule can apply to Blocked/Allowed senders, the Screener, or both.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Automation") {
                Toggle("Run rules automatically when new mail arrives", isOn: Bindable(store).autoRun)
                HStack {
                    Button("Apply All Rules to Inbox Now") {
                        store.applyNow(model: model)
                    }
                    .disabled(store.rules.isEmpty)
                    if store.lastMatchedCount > 0 {
                        Text("Last run matched \(store.lastMatchedCount) \(store.lastMatchedCount == 1 ? "conversation" : "conversations").")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showEditor) {
            if let rule = editingRule {
                RuleEditorView(rule: rule, store: store)
            }
        }
    }

    private func summary(for rule: VisualRule) -> String {
        var parts: [String] = []
        if !rule.conditions.isEmpty {
            let cond = rule.conditions.map { $0.type.rawValue }.joined(separator: " \(rule.logic.rawValue) ")
            parts.append("If \(cond)")
        }
        if !rule.actions.isEmpty {
            let act = rule.actions.map { $0.type.rawValue }.joined(separator: ", ")
            parts.append("→ \(act)")
        }
        var targets: [String] = []
        if rule.applyToSenderRules { targets.append("Blocked/Allowed") }
        if rule.applyToScreener { targets.append("Screener") }
        if !targets.isEmpty { parts.append("[\(targets.joined(separator: ", "))]") }
        return parts.joined(separator: " ")
    }
}

/// Preview of a rule.
struct RulePreviewView: View {
    let rule: VisualRule

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(rule.name.isEmpty ? "Unnamed Rule" : rule.name)
                .font(.headline)

            Divider()

            if !rule.conditions.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Conditions (\(rule.logic.rawValue))")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(rule.conditions) { c in
                        HStack(spacing: 6) {
                            Image(systemName: c.type.systemImage).foregroundStyle(.secondary)
                            Text(c.type.rawValue)
                            if c.negate { Text("NOT").font(.caption).foregroundStyle(.orange) }
                            if !c.text.isEmpty { Text(c.text).font(.body.monospaced()).foregroundStyle(.primary) }
                        }
                        .padding(.leading, 8)
                    }
                }
            }

            if !rule.actions.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Actions")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(rule.actions) { a in
                        HStack(spacing: 6) {
                            Image(systemName: a.type.systemImage).foregroundStyle(a.type.tint)
                            Text(a.type.rawValue)
                            if !a.text.isEmpty { Text(a.text).font(.body.monospaced()).foregroundStyle(.secondary) }
                        }
                        .padding(.leading, 8)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Applies to")
                    .font(.caption).foregroundStyle(.secondary)
                if rule.applyToSenderRules {
                    Label("Blocked & Allowed", systemImage: "hand.raised.fill").foregroundStyle(.red)
                }
                if rule.applyToScreener {
                    Label("Screener", systemImage: "person.crop.circle.badge.checkmark").foregroundStyle(.orange)
                }
                if !rule.applyToSenderRules && !rule.applyToScreener {
                    Text("None selected").foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Editor for a visual rule.
struct RuleEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: VisualRule
    let store: VisualRuleBuilderStore
    @State private var newConditionType: RuleConditionType = .from
    @State private var newActionType: RuleActionType = .block

    var body: some View {
        NavigationStack {
            Form {
                Section("Rule Name") {
                    TextField("Rule name", text: $rule.name)
                }

                Section("Conditions") {
                    if rule.conditions.isEmpty {
                        Text("No conditions yet — matches all messages")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(rule.conditions) { condition in
                            ConditionRow(condition: binding(for: condition))
                        }
                        .onDelete { rule.conditions.remove(atOffsets: $0) }
                        .onMove { rule.conditions.move(fromOffsets: $0, toOffset: $1) }
                    }

                    HStack {
                        Picker("Add condition", selection: $newConditionType) {
                            ForEach(RuleConditionType.allCases) { t in
                                Label(t.rawValue, systemImage: t.systemImage).tag(t)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 200)
                        Button("Add") {
                            rule.conditions.append(VisualRuleCondition(type: newConditionType))
                        }
                    }
                }

                if rule.conditions.count > 1 {
                    Picker("Logic", selection: $rule.logic) {
                        ForEach(RuleLogic.allCases) { l in Text(l.rawValue).tag(l) }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Actions") {
                    if rule.actions.isEmpty {
                        Text("No actions yet")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        ForEach(rule.actions) { action in
                            ActionRow(action: binding(for: action))
                        }
                        .onDelete { rule.actions.remove(atOffsets: $0) }
                        .onMove { rule.actions.move(fromOffsets: $0, toOffset: $1) }
                    }

                    HStack {
                        Picker("Add action", selection: $newActionType) {
                            ForEach(RuleActionType.allCases) { t in
                                Label(t.rawValue, systemImage: t.systemImage).tag(t)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 220)
                        Button("Add") {
                            rule.actions.append(VisualRuleAction(type: newActionType))
                        }
                    }
                }

                Section("Applies to") {
                    Toggle("Blocked & Allowed (SenderRules)", isOn: $rule.applyToSenderRules)
                    Toggle("Screener (First-time senders)", isOn: $rule.applyToScreener)
                }
            }
            .navigationTitle(rule.name.isEmpty ? "New Rule" : rule.name)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        if let i = store.rules.firstIndex(where: { $0.id == rule.id }) {
                            store.rules[i] = rule
                        }
                        dismiss()
                    }
                }
            }
        }
        .frame(width: 600, height: 700)
    }

    private func binding(for condition: VisualRuleCondition) -> Binding<VisualRuleCondition> {
        Binding(
            get: { rule.conditions.first { $0.id == condition.id } ?? condition },
            set: { if let i = rule.conditions.firstIndex(where: { $0.id == condition.id }) { rule.conditions[i] = $0 } }
        )
    }

    private func binding(for action: VisualRuleAction) -> Binding<VisualRuleAction> {
        Binding(
            get: { rule.actions.first { $0.id == action.id } ?? action },
            set: { if let i = rule.actions.firstIndex(where: { $0.id == action.id }) { rule.actions[i] = $0 } }
        )
    }
}

/// A condition row in the editor.
struct ConditionRow: View {
    @Binding var condition: VisualRuleCondition

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: condition.type.systemImage).foregroundStyle(.secondary).frame(width: 20)
            Picker("", selection: $condition.type) {
                ForEach(RuleConditionType.allCases) { t in Text(t.rawValue).tag(t) }
            }
            .labelsHidden()
            .frame(width: 130)

            if condition.type.supportsText {
                TextField("e.g. @example.com", text: $condition.text)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            } else {
                Text("—").foregroundStyle(.secondary).frame(width: 200, alignment: .leading)
            }

            Toggle("Not", isOn: $condition.negate).labelsHidden()
        }
    }
}

/// An action row in the editor.
struct ActionRow: View {
    @Binding var action: VisualRuleAction

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: action.type.systemImage).foregroundStyle(action.type.tint).frame(width: 20)
            Picker("", selection: $action.type) {
                ForEach(RuleActionType.allCases) { t in Text(t.rawValue).tag(t) }
            }
            .labelsHidden()
            .frame(width: 200)

            if action.type == .label || action.type == .moveToFolder || action.type == .forward {
                TextField("Label/Folder/Address", text: $action.text)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 200)
            } else {
                Text("—").foregroundStyle(.secondary).frame(width: 200, alignment: .leading)
            }
        }
    }
}
