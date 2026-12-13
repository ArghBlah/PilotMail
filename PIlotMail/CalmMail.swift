import Foundation
import AppKit

// MARK: - Calm email (Phase 4)
//
// Batched delivery: new mail waits out of sight until the next delivery time you set for that weekday.
// VIPs (people, @domains, or single conversations) always come straight through.
// Waiting On: conversations where you're expecting a reply, with a nudge when it's late.
// Newsletters: mail with an unsubscribe link gets its own tab, grouped by sender.
// Stalled projects: a gentle note when a project with open to-dos hasn't moved in a while.
// Everything here is saved on this Mac. Nothing changes in Gmail or iCloud unless you act.

/// A conversation you're waiting on a reply for.
struct WaitInfo: Codable, Hashable {
    var since: Date              // when you sent the message you want an answer to
    var days: Int                // nudge after this many days
    var repliedAt: Date?
    var repliedBy: String?
    var title: String
    var due: Date { Calendar.current.date(byAdding: .day, value: days, to: since) ?? since }
}

/// A new message you asked to track, before its conversation shows up in Sent.
struct PendingTrack: Codable, Hashable {
    let account: String
    let subject: String
    let at: Date
    let days: Int
}

@MainActor @Observable
final class CalmMail {
    static let shared = CalmMail()
    private let d = UserDefaults.standard

    // MARK: Settings (saved as you change them)

    var batchOn: Bool { didSet { d.set(batchOn, forKey: "batchOn") } }
    /// Delivery times for each weekday, as minutes after midnight. Index 0 = Sunday … 6 = Saturday.
    var schedule: [[Int]] { didSet { save(schedule, "batchSchedule") } }
    /// "Deliver now" moves the cutoff forward to this moment.
    var deliveredUntil: Date? { didSet { d.set(deliveredUntil, forKey: "deliveredUntil") } }
    var vipSenders: [String] { didSet { save(vipSenders, "vipSenders") } }          // addresses, or "@domain.com"
    var vipThreads: [String] { didSet { save(vipThreads, "vipThreads") } }          // conversation keys
    var vipNotify: Bool { didSet { d.set(vipNotify, forKey: "vipNotify") } }
    var newslettersOutOfInbox: Bool { didSet { d.set(newslettersOutOfInbox, forKey: "newslettersOutOfInbox") } }
    var notNewsletters: [String] { didSet { save(notNewsletters, "notNewsletters") } }
    var alwaysNewsletters: [String] { didSet { save(alwaysNewsletters, "alwaysNewsletters") } }
    var unsubscribed: [String: Date] { didSet { save(unsubscribed, "unsubscribed") } }
    var waitingDays: Int { didSet { d.set(waitingDays, forKey: "waitingDays") } }
    var suggestWaiting: Bool { didSet { d.set(suggestWaiting, forKey: "suggestWaiting") } }
    var waiting: [String: WaitInfo] { didSet { save(waiting, "waitingOn") } }
    var dismissedWaiting: [String] { didSet { save(dismissedWaiting, "dismissedWaiting") } }
    var pendingTracks: [PendingTrack] { didSet { save(pendingTracks, "pendingTracks") } }
    var stalledOn: Bool { didSet { d.set(stalledOn, forKey: "stalledOn") } }
    var stalledDays: Int { didSet { d.set(stalledDays, forKey: "stalledDays") } }
    var stalledSnooze: [String: Date] { didSet { save(stalledSnooze, "stalledSnooze") } }

    // MARK: Right now (not saved)

    /// Inbox conversations waiting for the next delivery.
    private(set) var held: Set<String> = []
    /// Conversations already delivered, so a new reply doesn't make one vanish while you're reading it.
    @ObservationIgnored private var visible: Set<String> = []
    /// Per sender: what happened when you pressed Unsubscribe.
    var unsubscribeStatus: [String: String] = [:]

    static let threeADay = [8 * 60, 12 * 60, 16 * 60]

    private init() {
        let d = UserDefaults.standard     // (self.d can't be used until everything is set)
        batchOn = d.bool(forKey: "batchOn")
        schedule = Self.load([[Int]].self, "batchSchedule").flatMap { $0.count == 7 ? $0 : nil }
            ?? (0..<7).map { $0 == 0 || $0 == 6 ? [10 * 60] : Self.threeADay }
        deliveredUntil = d.object(forKey: "deliveredUntil") as? Date
        vipSenders = Self.load([String].self, "vipSenders") ?? []
        vipThreads = Self.load([String].self, "vipThreads") ?? []
        vipNotify = d.object(forKey: "vipNotify") as? Bool ?? true
        newslettersOutOfInbox = d.object(forKey: "newslettersOutOfInbox") as? Bool ?? true
        notNewsletters = Self.load([String].self, "notNewsletters") ?? []
        alwaysNewsletters = Self.load([String].self, "alwaysNewsletters") ?? []
        unsubscribed = Self.load([String: Date].self, "unsubscribed") ?? [:]
        waitingDays = d.object(forKey: "waitingDays") as? Int ?? 3
        suggestWaiting = d.object(forKey: "suggestWaiting") as? Bool ?? true
        waiting = Self.load([String: WaitInfo].self, "waitingOn") ?? [:]
        dismissedWaiting = Self.load([String].self, "dismissedWaiting") ?? []
        pendingTracks = Self.load([PendingTrack].self, "pendingTracks") ?? []
        stalledOn = d.object(forKey: "stalledOn") as? Bool ?? true
        stalledDays = d.object(forKey: "stalledDays") as? Int ?? 7
        stalledSnooze = Self.load([String: Date].self, "stalledSnooze") ?? [:]
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { d.set(data, forKey: key) }
    }
    private static func load<T: Decodable>(_ type: T.Type, _ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    /// Refreshes synced Calm Mail preferences and Waiting On state after cloud sync updates UserDefaults.
    func reloadFromDefaults() {
        let d = UserDefaults.standard
        batchOn = d.bool(forKey: "batchOn")
        if let sched = Self.load([[Int]].self, "batchSchedule"), sched.count == 7 { schedule = sched }
        vipSenders = Self.load([String].self, "vipSenders") ?? []
        vipThreads = Self.load([String].self, "vipThreads") ?? []
        vipNotify = d.object(forKey: "vipNotify") as? Bool ?? true
        newslettersOutOfInbox = d.object(forKey: "newslettersOutOfInbox") as? Bool ?? true
        notNewsletters = Self.load([String].self, "notNewsletters") ?? []
        alwaysNewsletters = Self.load([String].self, "alwaysNewsletters") ?? []
        waitingDays = d.object(forKey: "waitingDays") as? Int ?? 3
        suggestWaiting = d.object(forKey: "suggestWaiting") as? Bool ?? true
        waiting = Self.load([String: WaitInfo].self, "waitingOn") ?? [:]
        dismissedWaiting = Self.load([String].self, "dismissedWaiting") ?? []
    }

    // MARK: - Batched delivery

    var hasTimes: Bool { schedule.contains { !$0.isEmpty } }
    var isBatching: Bool { batchOn && hasTimes }

    private func time(_ minutes: Int, on day: Date) -> Date {
        Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day) ?? day
    }

    /// The most recent delivery (scheduled, or when you pressed Deliver now). Mail newer than this waits.
    func cutoff(_ now: Date = Date()) -> Date {
        let cal = Calendar.current
        var best = Date.distantPast
        for back in 0...7 {
            let day = cal.date(byAdding: .day, value: -back, to: cal.startOfDay(for: now))!
            let wd = cal.component(.weekday, from: day) - 1
            if let t = schedule[wd].map({ time($0, on: day) }).filter({ $0 <= now }).max() { best = t; break }
        }
        return max(best, deliveredUntil ?? .distantPast)
    }

    /// The next scheduled delivery.
    func nextDelivery(_ now: Date = Date()) -> Date? {
        let cal = Calendar.current
        for ahead in 0...7 {
            let day = cal.date(byAdding: .day, value: ahead, to: cal.startOfDay(for: now))!
            let wd = cal.component(.weekday, from: day) - 1
            if let t = schedule[wd].map({ time($0, on: day) }).filter({ $0 > now }).min() { return t }
        }
        return nil
    }

    /// Works out what's held back. Called after mail loads and once a minute (that's what makes a delivery happen).
    func updateDelivery(_ m: AppModel, notify: Bool = true) {
        guard isBatching else {
            if !held.isEmpty { held = [] }
            visible = Set(m.inboxThreads.map(\.id))
            return
        }
        let cut = cutoff()
        var newHeld = Set<String>()
        for t in m.inboxThreads where t.date > cut && !t.lastFromMe && !visible.contains(t.id)
            && !isVIP(t, m) && !isAwaitedReply(t, m) {
            newHeld.insert(t.id)
        }
        let inboxIDs = Set(m.inboxThreads.map(\.id))
        let released = held.subtracting(newHeld).intersection(inboxIDs)
        if notify && released.count > 0 {
            Notifier.now(title: "Mail delivered",
                         body: "\(released.count) new conversation\(released.count == 1 ? "" : "s") in your inbox.", level: .quiet, group: .mail)
        }
        if newHeld != held { held = newHeld }
        visible = inboxIDs.subtracting(newHeld)
    }

    func deliverNow(_ m: AppModel) {
        deliveredUntil = Date()
        updateDelivery(m, notify: false)
    }

    // MARK: - VIPs

    func isVIPSender(_ address: String) -> Bool {
        let a = address.lowercased()
        guard !a.isEmpty else { return false }
        return vipSenders.contains { v in v.hasPrefix("@") ? a.hasSuffix(v) : v == a }
    }

    func isVIP(_ t: MailThread, _ m: AppModel) -> Bool {
        isVIPSender(t.fromAddress) || vipThreads.contains(m.groupKey(for: t.id) ?? t.id)
    }

    func isVIP(_ c: Conversation) -> Bool {
        vipThreads.contains(c.id) || c.threads.contains { isVIPSender($0.fromAddress) }
    }

    func toggleVIPSender(_ address: String) {
        let a = address.lowercased()
        guard !a.isEmpty else { return }
        if let i = vipSenders.firstIndex(of: a) { vipSenders.remove(at: i) } else { vipSenders.append(a) }
    }

    func toggleVIPThread(_ key: String) {
        if let i = vipThreads.firstIndex(of: key) { vipThreads.remove(at: i) } else { vipThreads.append(key) }
    }

    // MARK: - Newsletters

    func isNewsletter(_ t: MailThread, _ m: AppModel) -> Bool {
        let a = t.fromAddress
        if t.lastFromMe || notNewsletters.contains(a) || isVIP(t, m) { return false }
        if alwaysNewsletters.contains(a) { return true }
        return !t.unsubscribe.isEmpty || t.labelIDs.contains("CATEGORY_PROMOTIONS")
    }

    func markNotNewsletter(_ address: String) {
        alwaysNewsletters.removeAll { $0 == address }
        if !notNewsletters.contains(address) { notNewsletters.append(address) }
    }

    func markNewsletter(_ address: String) {
        notNewsletters.removeAll { $0 == address }
        if !alwaysNewsletters.contains(address) { alwaysNewsletters.append(address) }
    }

    // MARK: - Waiting on

    func isAwaitedReply(_ t: MailThread, _ m: AppModel) -> Bool {
        guard let w = waiting[m.groupKey(for: t.id) ?? t.id] else { return false }
        return !t.lastFromMe && t.date > w.since
    }

    func track(_ c: Conversation, days: Int? = nil) {
        let since = c.latest.lastFromMe ? c.date : Date()
        waiting[c.id] = WaitInfo(since: since, days: days ?? waitingDays, title: c.title)
        dismissedWaiting.removeAll { $0 == c.id }
    }

    func stopWaiting(_ key: String) { waiting[key] = nil }

    func dismissSuggestion(_ key: String) {
        if !dismissedWaiting.contains(key) { dismissedWaiting.append(key) }
    }

    /// From Compose: remember to track this message once it shows up in Sent.
    func trackAfterSending(account: String, subject: String, threadKey: String?) {
        if let key = threadKey {
            waiting[key] = WaitInfo(since: Date(), days: waitingDays, title: subject)
        } else {
            pendingTracks.append(PendingTrack(account: account, subject: subject, at: Date(), days: waitingDays))
        }
    }

    /// Notices replies to conversations you're waiting on, and matches new sent messages you asked to track.
    func checkWaiting(_ m: AppModel) {
        let pool = m.inboxThreads + m.reminderThreads + m.setAsideThreads + m.sentThreads
        // Messages sent from Compose with "track" ticked: find their conversation in Sent.
        if !pendingTracks.isEmpty {
            var left: [PendingTrack] = []
            for p in pendingTracks {
                if let t = m.sentThreads.first(where: { $0.account == p.account && $0.subject == p.subject && $0.date >= p.at.addingTimeInterval(-120) }) {
                    let key = m.groupKey(for: t.id) ?? t.id
                    waiting[key] = WaitInfo(since: t.date, days: p.days, title: p.subject)
                } else if Date().timeIntervalSince(p.at) < 3 * 86400 {
                    left.append(p)
                }
            }
            if left != pendingTracks { pendingTracks = left }
        }
        var changed = waiting
        for (key, w) in waiting {
            if let r = w.repliedAt {
                // Replies stay listed for 3 days, then tidy themselves away.
                if Date().timeIntervalSince(r) > 3 * 86400 { changed[key] = nil }
                continue
            }
            let keys = Set(m.memberKeys(key))
            guard let latest = pool.filter({ keys.contains($0.id) }).max(by: { $0.date < $1.date }) else { continue }
            if !latest.lastFromMe && latest.date > w.since {
                var nw = w
                nw.repliedAt = latest.date
                nw.repliedBy = latest.from
                changed[key] = nw
                if QuietTimes.shared.allowsAlert(account: latest.account, important: true) {     // (7.3)
                    Notifier.now(title: "\(latest.from) replied", body: w.title, level: .normal, group: .mail)
                }
            }
        }
        if changed != waiting { waiting = changed }
    }

    // MARK: - After mail loads

    /// Called whenever the inbox reloads. `before` is the inbox as it was ("key#messageCount"), to spot new mail.
    func mailArrived(_ m: AppModel, before: Set<String>) {
        if vipNotify && !before.isEmpty {
            for t in m.inboxThreads where t.unread && !t.lastFromMe && !before.contains("\(t.id)#\(t.messageCount)") && isVIP(t, m)
                && QuietTimes.shared.allowsAlert(account: t.account, important: true) {     // (7.3) work hours, Focus
                Notifier.now(title: "VIP · \(t.from)", body: t.subject, level: .normal, group: .mail)
            }
        }
        checkWaiting(m)
        updateDelivery(m)
    }

    /// Once a minute, from the app's timer.
    func tick(_ m: AppModel) { updateDelivery(m) }
}

// MARK: - Unsubscribing

enum Unsubscribe {
    struct Option {
        var web: URL?
        var mailTo: String?
        var mailSubject = "unsubscribe"
        var mailBody = "unsubscribe"
        var oneClick = false
        var isEmpty: Bool { web == nil && mailTo == nil }
    }

    /// Reads a List-Unsubscribe header: "<https://…>, <mailto:…?subject=…>".
    static func parse(_ header: String, oneClick: Bool) -> Option {
        var o = Option()
        for part in header.components(separatedBy: ",") {
            let s = part.trimmingCharacters(in: CharacterSet(charactersIn: " <>\t\r\n"))
            if s.lowercased().hasPrefix("http"), o.web == nil { o.web = URL(string: s) }
            if s.lowercased().hasPrefix("mailto:"), o.mailTo == nil, let c = URLComponents(string: s) {
                o.mailTo = c.path
                if let sub = c.queryItems?.first(where: { $0.name.lowercased() == "subject" })?.value { o.mailSubject = sub }
                if let b = c.queryItems?.first(where: { $0.name.lowercased() == "body" })?.value { o.mailBody = b }
            }
        }
        o.oneClick = oneClick && o.web?.scheme == "https"
        return o
    }

    /// Unsubscribes in the quietest way the sender allows. Returns a message to show.
    @MainActor
    static func run(_ t: MailThread, model: AppModel) async -> String {
        let o = parse(t.unsubscribe, oneClick: t.oneClickUnsubscribe)
        let store = CalmMail.shared
        if o.oneClick, let url = o.web {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("List-Unsubscribe=One-Click".utf8)
            if let result = try? await URLSession.shared.data(for: req),
               let code = (result.1 as? HTTPURLResponse)?.statusCode, (200..<300).contains(code) {
                store.unsubscribed[t.fromAddress] = Date()
                return "Unsubscribed. It can take a few days for the emails to stop."
            }
        }
        if let to = o.mailTo, !to.isEmpty {
            let ok = await model.send(from: t.account, to: to, cc: "", bcc: "", subject: o.mailSubject, body: o.mailBody,
                                      replyingTo: nil, attachments: [])
            if ok {
                store.unsubscribed[t.fromAddress] = Date()
                return "Sent an unsubscribe email from \(t.account). It can take a few days to stop."
            }
        }
        if let url = o.web {
            NSWorkspace.shared.open(url)
            store.unsubscribed[t.fromAddress] = Date()
            return "Opened the sender's unsubscribe page in your browser. Finish there."
        }
        return o.isEmpty ? "This sender didn't include an unsubscribe link. Try the link at the bottom of one of their emails."
                         : "Couldn't unsubscribe automatically. Try the link at the bottom of one of their emails."
    }
}

// MARK: - The model side

extension AppModel {
    /// Newsletter conversations, grouped by sender (newest sender first).
    func newsletterSections(_ included: Set<String>, index: ListIndex? = nil) -> [ConversationSection] {
        let ix = index ?? listIndex()      // (8.4) built once, not once per sender
        let calm = CalmMail.shared
        let threads = inboxThreads.filter { included.contains($0.account) && calm.isNewsletter($0, self) && !Receipts.shared.isReceipt($0) }   // (7.2)
        var bySender: [String: [MailThread]] = [:]
        for t in threads { bySender[t.fromAddress.isEmpty ? t.from : t.fromAddress, default: []].append(t) }
        return bySender.map { sender, ts in
            let convs = conversations(from: ts, ix).sorted { $0.date > $1.date }
            let name = convs.first?.from ?? sender
            return ConversationSection(title: "\(name) · \(convs.count)", items: convs, newsletterSender: sender)
        }
        .sorted { ($0.items.first?.date ?? .distantPast) > ($1.items.first?.date ?? .distantPast) }
    }

    /// Waiting On: replies that came in, late ones to nudge, ones still waiting, and suggestions from Sent.
    func waitingSections(_ included: Set<String>, index: ListIndex? = nil) -> [ConversationSection] {      // (8.4)
        let calm = CalmMail.shared
        let pool = conversations(from: (inboxThreads + reminderThreads + setAsideThreads + sentThreads)
            .filter { included.contains($0.account) }, index ?? listIndex())
        let now = Date()
        var replied: [Conversation] = [], late: [Conversation] = [], waitingList: [Conversation] = [], maybe: [Conversation] = []
        for c in pool {
            if let w = calm.waiting[c.id] {
                if w.repliedAt != nil { replied.append(c) }
                else if w.due < now { late.append(c) }
                else { waitingList.append(c) }
            } else if calm.suggestWaiting, c.latest.lastFromMe, !calm.dismissedWaiting.contains(c.id),
                      mail(c.latest.account)?.isGmail == true,
                      c.date < now.addingTimeInterval(-86400), c.date > now.addingTimeInterval(-14 * 86400),
                      metas[c.id]?.completed != true {
                maybe.append(c)
            }
        }
        func due(_ c: Conversation) -> Date { calm.waiting[c.id]?.due ?? .distantFuture }
        return [
            ConversationSection(title: "They replied", items: replied.sorted { $0.date > $1.date }),
            ConversationSection(title: "No reply yet · time for a nudge?", items: late.sorted { due($0) < due($1) }),
            ConversationSection(title: "Waiting for a reply", items: waitingList.sorted { due($0) < due($1) }),
            ConversationSection(title: "You wrote last, no answer yet · waiting on any of these?",
                                items: Array(maybe.sorted { $0.date > $1.date }.prefix(12)))
        ].filter { !$0.items.isEmpty }
    }

    // MARK: Stalled projects

    struct StalledProject: Identifiable {
        let project: Project
        let lastMoved: Date
        let next: TodoItem?
        let open: Int
        var id: String { project.id }
        var days: Int { Calendar.current.dateComponents([.day], from: lastMoved, to: Date()).day ?? 0 }
    }

    /// When something last happened in a project: a to-do added, finished or worked on, or new mail in its conversations.
    func lastActivity(_ p: Project) -> Date {
        var latest = p.createdAt
        for t in todos where t.projectID == p.id && t.deletedAt == nil {
            latest = max(latest, t.createdAt, t.doneAt ?? .distantPast, t.resumeNoteAt ?? .distantPast)
        }
        let threads = Dictionary((inboxThreads + reminderThreads + setAsideThreads + sentThreads).map { ($0.id, $0) },
                                 uniquingKeysWith: { a, _ in a })
        for (key, m) in metas where m.projectID == p.id {
            latest = max(latest, m.completedAt ?? .distantPast)
            for k in memberKeys(key) { if let t = threads[k] { latest = max(latest, t.date) } }
        }
        return latest
    }

    var stalledProjects: [StalledProject] {
        let calm = CalmMail.shared
        guard calm.stalledOn else { return [] }
        let limit = Date().addingTimeInterval(-Double(calm.stalledDays) * 86400)
        return projects.compactMap { p -> StalledProject? in
            guard !p.archived, (calm.stalledSnooze[p.id] ?? .distantPast) < Date() else { return nil }
            let open = liveTodos.filter { $0.projectID == p.id && !$0.done }
            guard !open.isEmpty else { return nil }
            let last = lastActivity(p)
            guard last < limit else { return nil }
            let next = open.sorted { ($0.priorityRaw, -($0.dueDate ?? .distantFuture).timeIntervalSince1970) > ($1.priorityRaw, -($1.dueDate ?? .distantFuture).timeIntervalSince1970) }.first
            return StalledProject(project: p, lastMoved: last, next: next, open: open.count)
        }
        .sorted { $0.lastMoved < $1.lastMoved }
    }
}
