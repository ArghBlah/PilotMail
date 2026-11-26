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
        Task { await syncFilters(model) }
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
            // Allowed addresses inside a blocked domain are left out of that domain's filter.
            let except = allowed.filter { $0 != e && Self.matches($0.hasPrefix("@") ? "x" + $0 : $0, e) }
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
