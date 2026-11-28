import SwiftUI
import AppKit

// MARK: - The Screener: first-time senders wait for a yes or no (7.5)
//
// Off unless you turn it on (Settings → Inbox → Calm Mail → First-time senders). When it's on, mail from
// someone new waits on the Screener tab instead of landing in your Inbox, and never sends a notification.
// One click decides:
// - Let In: their mail comes to the Inbox from now on (what's waiting included).
// - Keep Out: their mail skips the Inbox and goes quietly to the archive (All Mail). Nothing is deleted, and you
//   can change your mind in Settings.
// Never screened: people you've written to, your Always allowed senders, VIPs, and conversations with open
// to-dos or a project. Everyone already in your Inbox when you turn it on counts as let in, so it only catches
// people who are new from then on. Newsletters and receipts still go to their own tabs.

@MainActor @Observable
final class Screener {
    static let shared = Screener()
    @ObservationIgnored private let d = UserDefaults.standard

    private(set) var isOn: Bool { didSet { d.set(isOn, forKey: "screenerOn") } }
    /// Addresses or "@domain"s you let in.
    var allowedIn: [String] { didSet { d.set(allowedIn, forKey: "screenerLetIn") } }
    /// Addresses or "@domain"s you kept out.
    var keptOut: [String] { didSet { d.set(keptOut, forKey: "screenerKeptOut") } }
    /// Senders who were already in your Inbox when you turned the Screener on.
    private(set) var known: Set<String> { didSet { d.set(Array(known), forKey: "screenerKnown") } }

    @ObservationIgnored private var moving: Set<String> = []

    private init() {
        let ud = UserDefaults.standard
        isOn = ud.bool(forKey: "screenerOn")            // off by default
        allowedIn = ud.stringArray(forKey: "screenerLetIn") ?? []
        keptOut = ud.stringArray(forKey: "screenerKeptOut") ?? []
        known = Set(ud.stringArray(forKey: "screenerKnown") ?? [])
    }

    // MARK: Turning it on and off

    func setOn(_ on: Bool, model: AppModel) {
        if on && !isOn {
            // Everyone already in the Inbox counts as let in.
            known.formUnion(model.inboxThreads.map { $0.fromAddress.lowercased() }.filter { !$0.isEmpty })
        }
        isOn = on
        if !on && model.mailFilter == .screener { model.mailFilter = .inbox }
    }

    /// Screen the people who were already in your Inbox too, next time they write.
    func forgetKnown() { known = [] }

    // MARK: Who's who

    private static func listed(_ address: String, in list: [String]) -> Bool {
        list.contains { SenderRules.matches(address, $0) }
    }

    func isKeptOut(_ address: String) -> Bool {
        let a = address.lowercased()
        guard isOn, !a.isEmpty, !SenderRules.shared.isAllowed(a) else { return false }
        return Self.listed(a, in: keptOut)
    }

    /// You let them in, or they were in your Inbox when you turned the Screener on.
    func wasLetIn(_ address: String) -> Bool {
        let a = address.lowercased()
        return known.contains(a) || Self.listed(a, in: allowedIn)
    }

    /// Someone new: their mail waits on the Screener tab.
    func isWaiting(_ t: MailThread, _ m: AppModel) -> Bool {
        guard isOn, !t.lastFromMe else { return false }
        let a = t.fromAddress.lowercased()
        guard !a.isEmpty, !wasLetIn(a), !Self.listed(a, in: keptOut) else { return false }
        return !ContactBook.shared.hasWritten(to: a) && !SenderRules.shared.isAllowed(a) && !CalmMail.shared.isVIP(t, m)
    }

    // MARK: Deciding

    func admit(_ entry: String) {
        guard let e = SenderRules.normalize(entry) else { return }
        keptOut.removeAll { $0 == e }
        if !allowedIn.contains(e) { allowedIn.append(e) }
    }

    func keepOut(_ entry: String, model: AppModel) {
        guard let e = SenderRules.normalize(entry) else { return }
        allowedIn.removeAll { $0 == e }
        known.remove(e)
        if !keptOut.contains(e) { keptOut.append(e) }
        // What's in the Inbox from them now goes to the archive too.
        let out = model.inboxThreads.filter { !$0.lastFromMe && isKeptOut($0.fromAddress) }
        guard !out.isEmpty else { return }
        let ids = Set(out.map(\.id))
        model.inboxThreads.removeAll { ids.contains($0.id) }
        archive(out, model)
    }

    /// Takes them off both lists: they're screened again next time they write.
    func forget(_ entry: String) {
        allowedIn.removeAll { $0 == entry }
        keptOut.removeAll { $0 == entry }
    }

    // MARK: Acting on mail

    /// Takes kept-out senders' mail out of a freshly loaded inbox and archives it. Returns the rest.
    func screen(_ threads: [MailThread], model: AppModel) -> [MailThread] {
        guard isOn, !keptOut.isEmpty else { return threads }
        var keep: [MailThread] = [], out: [MailThread] = []
        for t in threads {
            if !t.lastFromMe && isKeptOut(t.fromAddress) { out.append(t) } else { keep.append(t) }
        }
        if !out.isEmpty { archive(out, model) }
        return keep
    }

    private func archive(_ threads: [MailThread], _ model: AppModel) {
        let todo = threads.filter { !moving.contains($0.id) }
        guard !todo.isEmpty else { return }
        for t in todo { moving.insert(t.id) }
        Task {
            for t in todo {
                try? await model.mail(t.account)?.modify(t.threadID, add: [], remove: ["INBOX"])
                moving.remove(t.id)
            }
        }
    }
}

extension MailFilter {
    /// The tabs to show: the Screener only while it's on.
    @MainActor static var visible: [MailFilter] {
        // (8.0) Tabs you've hidden in Settings → Features don't show either.
        reachable.filter { f in PilotFeature.forTab(f).map { Features.shared.isShown($0) } ?? true }
    }
    /// (8.0) Every tab you can open, hidden ones included (for the command bar).
    @MainActor static var reachable: [MailFilter] {
        allCases.filter { $0 != .screener || Screener.shared.isOn }
    }
}

extension AppModel {
    /// The Screener tab: one section per new sender, newest first.
    func screenerSections(_ included: Set<String>, index: ListIndex? = nil) -> [ConversationSection] {      // (8.4)
        let s = Screener.shared
        guard s.isOn else { return [] }
        let calm = CalmMail.shared, r = Receipts.shared
        let ix = index ?? listIndex()
        let waiting = inboxThreads.filter { t in
            included.contains(t.account) && !calm.held.contains(t.id) && s.isWaiting(t, self)
                && !(r.outOfInbox && r.isReceipt(t)) && !(calm.newslettersOutOfInbox && calm.isNewsletter(t, self))
        }
        let convs = conversations(from: waiting, ix)
            .filter { ix.openTodos($0.id).isEmpty && metas[$0.id]?.projectID == nil }
            .sorted { $0.date > $1.date }
        var order: [String] = []
        var buckets: [String: [Conversation]] = [:]
        var names: [String: String] = [:]
        for c in convs {
            let a = c.latest.fromAddress.lowercased()
            if buckets[a] == nil { order.append(a); names[a] = c.latest.from }
            buckets[a, default: []].append(c)
        }
        return order.map { a in
            let name = (names[a] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            return ConversationSection(title: name.isEmpty ? a : name, items: buckets[a] ?? [], screenerSender: a)
        }
    }

    /// How many new senders are waiting.
    var screenerWaitingCount: Int {
        screenerSections(Set(includedAccounts.map(\.email))).count
    }
}

// MARK: - Views

/// The heading over one new sender on the Screener tab: Let In or Keep Out.
struct ScreenerHeader: View {
    @Environment(AppModel.self) private var model
    let section: ConversationSection

    var body: some View {
        let sender = section.screenerSender ?? ""
        let domain = SenderRules.domain(of: sender)
        HStack(spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Text(section.title).lineLimit(1)
                if section.title.lowercased() != sender {
                    Text(sender).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            Button { withPilotAnimation { Screener.shared.admit(sender) } } label: {
                Label("Let In", systemImage: "checkmark").labelStyle(.titleAndIcon)
            }
            .controlSize(.small)
            .help("Their mail comes to your Inbox from now on, this one included.")
            Button { withPilotAnimation { Screener.shared.keepOut(sender, model: model) } } label: {
                Label("Keep Out", systemImage: "xmark").labelStyle(.titleAndIcon)
            }
            .controlSize(.small)
            .help("Their mail skips your Inbox and goes quietly to the archive. Nothing is deleted.")
            Menu {
                if let domain, !SenderRules.sharedDomains.contains(domain) {
                    Button("Let In Everyone at \(domain)") { withPilotAnimation { Screener.shared.admit("@" + domain) } }
                    Button("Keep Out Everyone at \(domain)") { withPilotAnimation { Screener.shared.keepOut("@" + domain, model: model) } }
                    Divider()
                }
                Button("Let In and Make a VIP") {
                    Screener.shared.admit(sender)
                    if !CalmMail.shared.isVIPSender(sender) { CalmMail.shared.toggleVIPSender(sender) }
                }
                Button("Block (Send to Spam)…") { SenderRules.shared.confirmBlock(sender, model: model) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
        }
        .textCase(nil)
    }
}

/// At the top of the Inbox while new senders are waiting.
struct ScreenerBanner: View {
    @Environment(AppModel.self) private var model
    @State private var screener = Screener.shared

    var body: some View {
        let n = screener.isOn ? model.screenerWaitingCount : 0
        if n > 0 {
            Button { withPilotAnimation { model.mailFilter = .screener } } label: {
                HStack(spacing: 8) {
                    Image(systemName: MailFilter.screener.icon).foregroundStyle(.orange)
                    Text(n == 1 ? "1 new sender is waiting for a yes or no" : "\(n) new senders are waiting for a yes or no")
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("Screen").foregroundStyle(Color.accentColor)
                }
                .font(.callout)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open the Screener tab")
            Divider()
        }
    }
}

/// Right-click a conversation: Let In / Keep Out.
struct ScreenerMenuItems: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    @State private var screener = Screener.shared

    var body: some View {
        let t = conversation.latest
        let sender = t.fromAddress
        if screener.isOn && !sender.isEmpty && !t.lastFromMe {
            if screener.isWaiting(t, model) {
                Button("Let Sender In") { withPilotAnimation { screener.admit(sender) } }
                Button("Keep Sender Out") { withPilotAnimation { screener.keepOut(sender, model: model) } }
            } else if screener.wasLetIn(sender) && !ContactBook.shared.hasWritten(to: sender) {
                Button("Keep Sender Out") { withPilotAnimation { screener.keepOut(sender, model: model) } }
            }
        }
    }
}

/// Settings → Calm Mail: First-time senders.
struct ScreenerSettings: View {
    @Environment(AppModel.self) private var model
    @State private var screener = Screener.shared

    var body: some View {
        Section("First-time senders") {
            Toggle("Screen people who've never emailed you before",
                   isOn: Binding(get: { screener.isOn }, set: { screener.setOn($0, model: model) }))
            Text("Off unless you turn it on. Mail from someone new waits on the Screener tab instead of your Inbox, and never sends a notification. Let them in once and their mail comes straight through from then on. Keep them out and it goes quietly to the archive (nothing is deleted). People you've written to, Always allowed senders and VIPs are never screened. Everyone already in your Inbox when you turn this on counts as let in.")
                .font(.caption).foregroundStyle(.secondary)
            if screener.isOn {
                if !screener.allowedIn.isEmpty {
                    DisclosureGroup("Let in (\(screener.allowedIn.count))") {
                        ForEach(screener.allowedIn, id: \.self) { s in
                            HStack {
                                Text(s)
                                Spacer()
                                Button("Keep Out") { screener.keepOut(s, model: model) }.controlSize(.small)
                                Button("Remove") { screener.forget(s) }.controlSize(.small)
                                    .help("They're screened again next time they write.")
                            }
                        }
                    }
                }
                if !screener.keptOut.isEmpty {
                    DisclosureGroup("Kept out (\(screener.keptOut.count))") {
                        ForEach(screener.keptOut, id: \.self) { s in
                            HStack {
                                Text(s)
                                Spacer()
                                Button("Let In") { screener.admit(s) }.controlSize(.small)
                                    .help("Their next email reaches your Inbox. Earlier ones are in the archive.")
                                Button("Remove") { screener.forget(s) }.controlSize(.small)
                                    .help("They're screened again next time they write.")
                            }
                        }
                    }
                }
                if !screener.known.isEmpty {
                    HStack {
                        Text("\(screener.known.count) people were already in your Inbox when you turned this on, so they come straight through.")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Button("Screen Them Too") { screener.forgetKnown() }.controlSize(.small)
                            .help("Anyone in your Inbox you haven't let in or written to moves to the Screener tab.")
                    }
                }
            }
        }
    }
}
