import SwiftUI

// MARK: - Calm Mail on the iPhone (iPhone 4.1)
//
// The same calm Inbox as your Mac, following the choices you've made there (they come through Sync To-dos):
// - Tabs above the Inbox: Inbox · Screener (only while it's on) · Newsletters · Receipts.
// - Newsletters and receipts wait on their own tabs (if that's how your Mac has it). Ones with open to-dos stay.
// - The Screener: people writing for the first time wait for a yes or no. Let In or Keep Out from the iPhone too.
// - VIPs always come straight through. Blocked and muted senders stay out of sight (your Mac moves them).
// - Deliveries: if your Mac delivers mail at set times, the iPhone holds new mail until the same times.
// - Long-press a conversation to teach it: VIP, Not a Newsletter, Move Sender to Receipts, and so on.
//
// How the settings travel: the iPhone keeps an exact copy of every setting record your Macs send, even the
// ones it doesn't use, and only ever adds or removes the entries you change here. So it can't wipe anything
// on your Mac. Without sync, the same choices simply stay on this iPhone.

/// A setting's value, in exactly the same shape as the Mac's (PlistValue in Sync.swift), so the records match.
indirect enum PhoneSettingValue: Codable, Equatable {
    case b(Bool), i(Int64), d(Double), s(String), t(Int64), x(Data), a([PhoneSettingValue]), m([String: PhoneSettingValue])
}

/// One setting record as it was received (or made here).
struct StoredSettingRecord: Codable, Equatable {
    var h: String
    var d: String
}

/// The tabs above the Inbox.
enum PhoneMailTab: String, CaseIterable, Identifiable {
    case inbox, notes, setAside, waiting, screener, newsletters, receipts
    var id: String { rawValue }
    var title: String {
        switch self {
        case .inbox: return "Inbox"
        case .notes: return "Notes"
        case .setAside: return "Set Aside"
        case .waiting: return "Waiting On"
        case .screener: return "Screener"
        case .newsletters: return "Newsletters"
        case .receipts: return "Receipts"
        }
    }
    var icon: String {
        switch self {
        case .inbox: return "tray"
        case .notes: return "note.text"
        case .setAside: return "rectangle.stack"
        case .waiting: return "hourglass"
        case .screener: return "person.crop.circle.badge.questionmark"
        case .newsletters: return "newspaper"
        case .receipts: return "bag"
        }
    }
}

/// A conversation you're waiting for a reply on (iPhone Waiting On tab).
struct PhoneWaitInfo: Codable, Equatable {
    let since: Date
    var days: Int
    var title: String
    var repliedAt: Date? = nil
    var repliedBy: String? = nil

    var daysWaiting: Int { max(0, Calendar.current.dateComponents([.day], from: since, to: Date()).day ?? 0) }
    var isOverdue: Bool { repliedAt == nil && daysWaiting >= days }
}

private struct PhonePendingTrack: Codable, Equatable {
    let account: String
    let subject: String
    let at: Date
    let days: Int
}

/// A group of conversations on a tab: one sender (Newsletters, Screener) or one month (Receipts).
struct PhoneMailGroup: Identifiable {
    let id: String
    let title: String
    var sender: String? = nil
    let threads: [MailThread]
}

@MainActor @Observable
final class PhoneCalm {
    static let shared = PhoneCalm()
    static let sep = "\u{1F}"            // the Mac's separator between a list's name and one entry

    /// Every setting record, by id ("key", or "key␟entry" for one entry of a list).
    private(set) var records: [String: StoredSettingRecord] = [:]
    /// The settings couldn't be saved just now: sync leaves settings alone until they can be.
    private(set) var unreadable = false

    @ObservationIgnored private var lists: [String: Set<String>] = [:]
    @ObservationIgnored private var values: [String: PhoneSettingValue] = [:]

    /// When you last pressed Deliver Now on this iPhone (each device has its own, like each Mac).
    var deliveredUntil: Date? {
        didSet { UserDefaults.standard.set(deliveredUntil, forKey: "phoneDeliveredUntil") }
    }
    /// People you've written to (from Sent), so the Screener doesn't stop them.
    private(set) var wroteTo: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "phoneWroteTo") ?? [])
    @ObservationIgnored private var applyingSync = false
    /// Conversations you're waiting for a reply on (synced with macOS via "waitingOn").
    private(set) var waiting: [String: PhoneWaitInfo] = {
        guard let data = UserDefaults.standard.data(forKey: "phoneWaitingOn"),
              let map = try? JSONDecoder().decode([String: PhoneWaitInfo].self, from: data) else { return [:] }
        return map
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(waiting) {
                UserDefaults.standard.set(data, forKey: "phoneWaitingOn")
                if !applyingSync { setData("waitingOn", data) }
            }
        }
    }
    var waitingDays: Int = max(1, UserDefaults.standard.integer(forKey: "phoneWaitingDays") == 0 ? 3 : UserDefaults.standard.integer(forKey: "phoneWaitingDays")) {
        didSet {
            UserDefaults.standard.set(waitingDays, forKey: "phoneWaitingDays")
            if !applyingSync { setInt("waitingDays", waitingDays) }
        }
    }
    @ObservationIgnored private var pendingTracks: [PhonePendingTrack] = {
        guard let data = UserDefaults.standard.data(forKey: "phonePendingTracks"),
              let list = try? JSONDecoder().decode([PhonePendingTrack].self, from: data) else { return [] }
        return list
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(pendingTracks) { UserDefaults.standard.set(data, forKey: "phonePendingTracks") }
        }
    }
    @ObservationIgnored private var sentChecked: [String: Date] =
        (UserDefaults.standard.dictionary(forKey: "phoneSentChecked") as? [String: Date]) ?? [:]
    @ObservationIgnored private var checkingSent = false

    private init() {
        deliveredUntil = UserDefaults.standard.object(forKey: "phoneDeliveredUntil") as? Date
        load()
        rebuild()
        NoteChecklistStore.shared.onSave = { [weak self] data in
            self?.setData(NoteChecklistStore.storageKey, data)
        }
    }

    // MARK: Saved on the iPhone

    private static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Sync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("settings.json")
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.fileURL) else { return }      // none yet: fine
        if let r = try? JSONDecoder().decode([String: StoredSettingRecord].self, from: data) {
            records = r
        } else {
            // Damaged: put it aside and start empty. Sync then brings every setting back from your Mac
            // (it never treats an empty copy as "delete everything").
            let aside = Self.fileURL.deletingLastPathComponent().appendingPathComponent("settings-damaged.json")
            try? FileManager.default.removeItem(at: aside)
            try? FileManager.default.moveItem(at: Self.fileURL, to: aside)
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(records) else { return }
        do {
            try data.write(to: Self.fileURL, options: .atomic)
            unreadable = false
        } catch {
            unreadable = true
        }
    }

    private func rebuild() {
        var l: [String: Set<String>] = [:]
        var v: [String: PhoneSettingValue] = [:]
        for (id, r) in records {
            if let range = id.range(of: Self.sep) {
                l[String(id[..<range.lowerBound]), default: []].insert(String(id[range.upperBound...]))
            } else if let pv = SyncCoding.decode(PhoneSettingValue.self, r.d) {
                v[id] = pv
            }
        }
        lists = l
        values = v
        mirrorSyncedState()
    }

    /// Mirrors synced macOS settings (Waiting On, Self-Note rules, Note Checklists) into local iOS stores.
    private func mirrorSyncedState() {
        applyingSync = true
        defer { applyingSync = false }
        if case .x(let data) = values["waitingOn"],
           let remote = try? JSONDecoder().decode([String: PhoneWaitInfo].self, from: data),
           remote != waiting {
            waiting = remote
        }
        if case .i(let days) = values["waitingDays"], days >= 1, Int(days) != waitingDays {
            waitingDays = Int(days)
        }
        if let on = boolValue(SelfNoteRules.enabledKey) {
            SelfNoteRules.isOn = on
        }
        if case .a(let arr) = values[SelfNoteRules.addressesKey] {
            let addrs = arr.compactMap { if case .s(let s) = $0 { return s }; return nil }
            if !addrs.isEmpty { SelfNoteRules.addresses = addrs }
        }
        if case .s(let calTitle) = values[SelfNoteRules.calendarTitleKey], !calTitle.isEmpty {
            SelfNoteRules.calendarTitle = calTitle
        }
        if case .s(let calSource) = values[SelfNoteRules.calendarSourceKey], !calSource.isEmpty {
            SelfNoteRules.calendarSource = calSource
        }
        if case .x(let data) = values[NoteChecklistStore.storageKey] {
            UserDefaults.standard.set(data, forKey: NoteChecklistStore.storageKey)
            NoteChecklistStore.shared.reload()
        }
    }

    private func boolValue(_ key: String) -> Bool? {
        switch values[key] {
        case .b(let v): return v
        case .i(let n): return n != 0
        default: return nil
        }
    }

    // MARK: Sync's side

    /// The records as sync sees them on this iPhone.
    var localRecords: [String: LocalRecord] {
        records.mapValues { LocalRecord(h: $0.h, d: $0.d) }
    }

    /// Changes from your Macs (a record with no contents means it was removed there).
    func applyFromSync(_ changes: [String: SyncRecord]) -> Set<String> {
        guard !changes.isEmpty else { return [] }
        for (id, r) in changes {
            if let d = r.d { records[id] = StoredSettingRecord(h: r.h, d: d) } else { records[id] = nil }
        }
        save()
        rebuild()
        return Set(changes.keys)
    }

    // MARK: Changes made here

    private func changed() {
        save()
        rebuild()
        PhoneSync.shared.syncSoon(5)
    }

    func setBool(_ key: String, _ value: Bool) {
        guard let text = SyncCoding.text(PhoneSettingValue.b(value)) else { return }
        records[key] = StoredSettingRecord(h: SyncCoding.hash(text), d: text)
        changed()
    }

    func setInt(_ key: String, _ value: Int) {
        guard let text = SyncCoding.text(PhoneSettingValue.i(Int64(value))) else { return }
        records[key] = StoredSettingRecord(h: SyncCoding.hash(text), d: text)
        changed()
    }

    func setData(_ key: String, _ data: Data) {
        guard let text = SyncCoding.text(PhoneSettingValue.x(data)) else { return }
        records[key] = StoredSettingRecord(h: SyncCoding.hash(text), d: text)
        changed()
    }

    private func add(_ key: String, _ entry: String) {
        let id = key + Self.sep + entry
        guard records[id] == nil else { return }
        records[id] = StoredSettingRecord(h: "1", d: "1")      // the Mac's way of saying "this entry is in the list"
    }

    private func remove(_ key: String, _ entry: String) {
        records[key + Self.sep + entry] = nil
    }

    func list(_ key: String) -> Set<String> { lists[key] ?? [] }

    func bool(_ key: String, _ fallback: Bool) -> Bool {
        switch values[key] {
        case .b(let v): return v
        case .i(let n): return n != 0
        default: return fallback
        }
    }

    // MARK: Waiting On

    func isTracking(_ threadID: String) -> Bool { waiting[threadID] != nil }

    func waitInfo(for threadID: String) -> PhoneWaitInfo? { waiting[threadID] }

    func isAwaitedReply(_ t: MailThread) -> Bool {
        guard let w = waiting[t.id] else { return false }
        return !t.lastFromMe && t.date > w.since
    }

    func track(_ t: MailThread, days: Int? = nil) {
        let since = t.lastFromMe ? t.date : Date()
        waiting[t.id] = PhoneWaitInfo(since: since, days: days ?? waitingDays, title: t.subject)
    }

    func stopWaiting(_ id: String) {
        waiting[id] = nil
    }

    func trackAfterSending(account: String, subject: String, threadKey: String?) {
        if let key = threadKey {
            waiting[key] = PhoneWaitInfo(since: Date(), days: waitingDays, title: subject)
        } else {
            pendingTracks.append(PhonePendingTrack(account: account, subject: subject, at: Date(), days: waitingDays))
        }
    }

    /// Updates Waiting On status from fresh inbox, set-aside, and sent conversations.
    func checkWaiting(inbox: [MailThread], setAside: [MailThread], sent: [MailThread]) {
        let pool = inbox + setAside + sent
        if !pendingTracks.isEmpty {
            var left: [PhonePendingTrack] = []
            for p in pendingTracks {
                if let t = sent.first(where: { $0.account == p.account && $0.subject == p.subject && $0.date >= p.at.addingTimeInterval(-120) }) {
                    waiting[t.id] = PhoneWaitInfo(since: t.date, days: p.days, title: p.subject)
                } else if Date().timeIntervalSince(p.at) < 3 * 86400 {
                    left.append(p)
                }
            }
            if left != pendingTracks { pendingTracks = left }
        }
        var updated = waiting
        for (id, w) in waiting {
            if let r = w.repliedAt {
                if Date().timeIntervalSince(r) > 3 * 86400 { updated[id] = nil }
                continue
            }
            guard let latest = pool.filter({ $0.id == id }).max(by: { $0.date < $1.date }) else { continue }
            if !latest.lastFromMe && latest.date > w.since {
                var nw = w
                nw.repliedAt = latest.date
                nw.repliedBy = latest.from
                updated[id] = nw
            }
        }
        if updated != waiting { waiting = updated }
    }

    /// Waiting On sections: Replied, Overdue, and Still Waiting.
    func waitingGroups(pool: [MailThread]) -> [(title: String, items: [(thread: MailThread, info: PhoneWaitInfo)])] {
        var byID: [String: MailThread] = [:]
        for t in pool {
            if let existing = byID[t.id], existing.date >= t.date { continue }
            byID[t.id] = t
        }
        var replied: [(MailThread, PhoneWaitInfo)] = []
        var overdue: [(MailThread, PhoneWaitInfo)] = []
        var active: [(MailThread, PhoneWaitInfo)] = []
        for (id, info) in waiting {
            let t = byID[id] ?? MailThread(
                account: String(id.split(separator: "|").first ?? ""),
                threadID: String(id.split(separator: "|").last ?? ""),
                subject: info.title.isEmpty ? "(no subject)" : info.title,
                from: info.repliedBy ?? "",
                participants: [],
                snippet: "",
                date: info.repliedAt ?? info.since,
                unread: info.repliedAt != nil,
                messageCount: 1,
                labelIDs: []
            )
            if info.repliedAt != nil { replied.append((t, info)) }
            else if info.isOverdue { overdue.append((t, info)) }
            else { active.append((t, info)) }
        }
        var out: [(String, [(MailThread, PhoneWaitInfo)])] = []
        if !replied.isEmpty { out.append(("Replied", replied.sorted { ($0.1.repliedAt ?? .distantPast) > ($1.1.repliedAt ?? .distantPast) })) }
        if !overdue.isEmpty { out.append(("Waiting a while", overdue.sorted { $0.1.since < $1.1.since })) }
        if !active.isEmpty { out.append(("Waiting", active.sorted { $0.1.since > $1.1.since })) }
        return out
    }

    // MARK: Who's who (the Mac's rules)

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
        let d = String(address[address.index(after: at)...])
        return d.isEmpty ? nil : d
    }

    /// Big free mail services: "everyone at gmail.com" is never offered.
    static let sharedDomains: Set<String> = [
        "gmail.com", "googlemail.com", "icloud.com", "me.com", "mac.com", "outlook.com", "hotmail.com", "live.com",
        "msn.com", "yahoo.com", "aol.com", "proton.me", "protonmail.com", "gmx.com", "mail.com", "comcast.net",
        "att.net", "verizon.net"
    ]

    /// "@example.com" also covers its subdomains (news.example.com).
    private static func matches(_ address: String, _ entry: String) -> Bool {
        if entry.hasPrefix("@") { return address.hasSuffix(entry) || address.hasSuffix("." + entry.dropFirst()) }
        return address == entry
    }

    private func listed(_ address: String, _ key: String) -> Bool {
        let a = address.lowercased()
        return !a.isEmpty && list(key).contains { Self.matches(a, $0) }
    }

    func isAllowed(_ a: String) -> Bool { listed(a, "allowedSenders") }
    func isBlocked(_ a: String) -> Bool { !isAllowed(a) && listed(a, "blockedSenders") }

    func isMuted(_ t: MailThread) -> Bool {
        if case .m(let muted) = values["mutedConversations"] { return muted[t.id] != nil }
        return false
    }

    // VIPs
    func isVIPSender(_ address: String) -> Bool {
        let a = address.lowercased()
        guard !a.isEmpty else { return false }
        return list("vipSenders").contains { v in v.hasPrefix("@") ? a.hasSuffix(v) : v == a }
    }
    func isVIP(_ t: MailThread) -> Bool { isVIPSender(t.fromAddress) || list("vipThreads").contains(t.id) }

    func toggleVIP(_ address: String) {
        let a = address.lowercased()
        guard !a.isEmpty else { return }
        if list("vipSenders").contains(a) { remove("vipSenders", a) } else { add("vipSenders", a) }
        changed()
    }

    // Newsletters
    var newslettersOut: Bool { bool("newslettersOutOfInbox", true) }

    func isNewsletter(_ t: MailThread) -> Bool {
        let a = t.fromAddress
        if t.lastFromMe || list("notNewsletters").contains(a) || isVIP(t) { return false }
        if list("alwaysNewsletters").contains(a) { return true }
        return !t.unsubscribe.isEmpty || t.labelIDs.contains("CATEGORY_PROMOTIONS")
    }

    func markNotNewsletter(_ a: String) { remove("alwaysNewsletters", a); add("notNewsletters", a); changed() }
    func markNewsletter(_ a: String) { remove("notNewsletters", a); add("alwaysNewsletters", a); changed() }

    // Receipts (the same words as the Mac's InboxTidy.swift)
    var receiptsOut: Bool { bool("receiptsOutOfInbox", true) }

    private static let subjectWords: [String] = [
        "receipt", "your order", "order confirm", "order #", "order no", "order number", "order is ", "order has ",
        "has shipped", "have shipped", "shipped:", "shipment", "out for delivery", "delivered:", "was delivered",
        "has been delivered", "delivery update", "tracking number", "invoice", "payment received", "payment confirm",
        "thanks for your payment", "thank you for your payment", "your payment", "purchase", "booking confirm",
        "reservation confirm", "your booking", "your reservation", "your trip", "e-ticket", "itinerary", "refund",
        "subscription renew", "renewal confirm", "your bill", "billing statement", "statement is ready",
        "thank you for your order", "thanks for your order", "order received", "pickup", "ready for pickup"
    ]
    private static let senderWords = ["receipt", "orders@", "order@", "order-update", "shipment", "shipping@",
                                      "billing@", "invoice", "payments@", "auto-confirm", "ship-confirm",
                                      "digital-no-reply", "bookings@", "reservations@", "tickets@"]

    func isReceipt(_ t: MailThread) -> Bool {
        let a = t.fromAddress
        if t.lastFromMe || list("notReceipts").contains(a) { return false }
        if list("alwaysReceipts").contains(a) { return true }
        let s = t.subject.lowercased()
        if Self.subjectWords.contains(where: s.contains) { return true }
        return Self.senderWords.contains(where: a.contains)
    }

    func markNotReceipt(_ a: String) { remove("alwaysReceipts", a); add("notReceipts", a); changed() }
    func markReceipt(_ a: String) { remove("notReceipts", a); add("alwaysReceipts", a); changed() }

    // The Screener
    var screenerOn: Bool { bool("screenerOn", false) }

    func isKeptOut(_ address: String) -> Bool {
        screenerOn && !isAllowed(address) && listed(address, "screenerKeptOut")
    }

    func wasLetIn(_ address: String) -> Bool {
        let a = address.lowercased()
        return list("screenerKnown").contains(a) || listed(a, "screenerLetIn")
    }

    /// Someone new: they wait on the Screener tab.
    func isWaiting(_ t: MailThread, sentTo: Set<String>) -> Bool {
        guard screenerOn, !t.lastFromMe else { return false }
        let a = t.fromAddress.lowercased()
        guard !a.isEmpty, !wasLetIn(a), !listed(a, "screenerKeptOut") else { return false }
        // You've written in this conversation, or to them before: not a stranger.
        if t.labelIDs.contains("SENT") || wroteTo.contains(a) || sentTo.contains(a) { return false }
        return !isAllowed(a) && !isVIP(t)
    }

    /// Turns the Screener on: everyone in your Inbox now counts as let in (the same as on the Mac).
    func turnScreenerOn(_ on: Bool, inbox: [MailThread]) {
        if on {
            for a in Set(inbox.map { $0.fromAddress.lowercased() }) where !a.isEmpty { add("screenerKnown", a) }
        }
        setBool("screenerOn", on)
    }

    func letIn(_ entry: String) {
        guard let e = Self.normalize(entry) else { return }
        remove("screenerKeptOut", e)
        add("screenerLetIn", e)
        changed()
    }

    /// Keeps them out, and archives what's in your Inbox from them now.
    func keepOut(_ entry: String, model: PhoneModel) {
        guard let e = Self.normalize(entry) else { return }
        remove("screenerLetIn", e)
        remove("screenerKnown", e)
        add("screenerKeptOut", e)
        changed()
        let out = model.inbox.filter { !$0.lastFromMe && isKeptOut($0.fromAddress) }
        model.archiveQuietly(out)
    }

    /// Off both lists: they're screened again next time they write.
    func forgetScreened(_ entry: String) {
        remove("screenerLetIn", entry)
        remove("screenerKeptOut", entry)
        changed()
    }

    /// Looks in your Gmail Sent mail for people waiting on the Screener, a few at a time.
    /// Your Mac knows everyone you've ever written to; the iPhone checks like this instead.
    func checkSent(_ waiting: [MailThread], model: PhoneModel) async {
        guard !checkingSent else { return }
        checkingSent = true
        defer { checkingSent = false }
        let week = Date().addingTimeInterval(-7 * 24 * 3600)
        var seen: Set<String> = []
        var asked = 0
        for t in waiting {
            let a = t.fromAddress.lowercased()
            guard asked < 8, !a.isEmpty, seen.insert(a).inserted, (sentChecked[a] ?? .distantPast) < week else { continue }
            for acct in model.accounts where !acct.isIMAP {
                guard let svc = model.mail(acct.email), let expr = SearchExpr.parse("in:sent to:\(a)") else { continue }
                asked += 1
                if let found = try? await svc.search(expr, max: 1), !found.isEmpty {
                    wroteTo.insert(a)
                    break
                }
            }
            sentChecked[a] = Date()
        }
        UserDefaults.standard.set(Array(wroteTo), forKey: "phoneWroteTo")
        UserDefaults.standard.set(sentChecked, forKey: "phoneSentChecked")
    }

    // MARK: Deliveries (the Mac's times)

    var batchOn: Bool { bool("batchOn", false) }

    /// Minutes after midnight, for each day (Sunday first).
    var schedule: [[Int]] {
        if case .x(let data) = values["batchSchedule"], let s = try? JSONDecoder().decode([[Int]].self, from: data), s.count == 7 {
            return s
        }
        return Array(repeating: [8 * 60, 12 * 60, 16 * 60], count: 7)
    }

    var isBatching: Bool { batchOn && schedule.contains { !$0.isEmpty } }

    private func time(_ minutes: Int, on day: Date) -> Date {
        Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day) ?? day
    }

    /// The most recent delivery. Mail newer than this waits.
    func cutoff(_ now: Date = Date()) -> Date {
        let cal = Calendar.current
        let s = schedule
        var best = Date.distantPast
        for back in 0...7 {
            let day = cal.date(byAdding: .day, value: -back, to: cal.startOfDay(for: now))!
            let wd = cal.component(.weekday, from: day) - 1
            if let t = s[wd].map({ time($0, on: day) }).filter({ $0 <= now }).max() { best = t; break }
        }
        return max(best, deliveredUntil ?? .distantPast)
    }

    func nextDelivery(_ now: Date = Date()) -> Date? {
        let cal = Calendar.current
        let s = schedule
        for ahead in 0...7 {
            let day = cal.date(byAdding: .day, value: ahead, to: cal.startOfDay(for: now))!
            let wd = cal.component(.weekday, from: day) - 1
            if let t = s[wd].map({ time($0, on: day) }).filter({ $0 > now }).min() { return t }
        }
        return nil
    }

    func isHeld(_ t: MailThread, cutoff: Date) -> Bool {
        isBatching && t.date > cutoff && !t.lastFromMe && !isVIP(t)
    }

    func deliverNow() { deliveredUntil = Date() }

    // MARK: What each tab shows

    /// Open to-dos tied to conversations (those stay in the Inbox whatever they are).
    private func todoKeys() -> Set<String> {
        Set(PhoneTodos.shared.live.filter { !$0.done }.compactMap(\.conversationKey))
    }

    /// Out of sight everywhere: blocked, muted, or kept out by the Screener.
    private func hidden(_ t: MailThread) -> Bool {
        !t.lastFromMe && (isBlocked(t.fromAddress) || isKeptOut(t.fromAddress)) || isMuted(t)
    }

    func inbox(_ all: [MailThread], sentTo: Set<String>, myAccounts: Set<String> = []) -> [MailThread] {
        let keys = todoKeys()
        let cut = cutoff()
        return all.filter { t in
            if hidden(t) || isHeld(t, cutoff: cut) { return false }
            if SelfNoteRules.isNote(t, myAccounts: myAccounts) { return false }
            let away = isWaiting(t, sentTo: sentTo) || (receiptsOut && isReceipt(t)) || (newslettersOut && isNewsletter(t))
            return !away || keys.contains(t.id)
        }
    }

    func notes(_ all: [MailThread], myAccounts: Set<String>) -> [MailThread] {
        all.filter { !hidden($0) && SelfNoteRules.isNote($0, myAccounts: myAccounts) }
            .sorted { $0.date > $1.date }
    }

    func heldCount(_ all: [MailThread]) -> Int {
        let cut = cutoff()
        return all.filter { !hidden($0) && isHeld($0, cutoff: cut) }.count
    }

    func screener(_ all: [MailThread], sentTo: Set<String>) -> [PhoneMailGroup] {
        let keys = todoKeys()
        let cut = cutoff()
        let waiting = all.filter { t in
            !hidden(t) && !isHeld(t, cutoff: cut) && isWaiting(t, sentTo: sentTo) && !keys.contains(t.id)
                && !(receiptsOut && isReceipt(t)) && !(newslettersOut && isNewsletter(t))
        }
        return bySender(waiting, prefix: "screener")
    }

    func newsletters(_ all: [MailThread]) -> [PhoneMailGroup] {
        bySender(all.filter { !hidden($0) && isNewsletter($0) && !isReceipt($0) }, prefix: "news")
    }

    func receipts(_ all: [MailThread]) -> [PhoneMailGroup] {
        let list = all.filter { !hidden($0) && isReceipt($0) }.sorted { $0.date > $1.date }
        var order: [String] = []
        var buckets: [String: [MailThread]] = [:]
        let cal = Calendar.current
        for t in list {
            let title = cal.isDate(t.date, equalTo: Date(), toGranularity: .month) ? "This month"
                : t.date.formatted(.dateTime.month(.wide).year())
            if buckets[title] == nil { order.append(title) }
            buckets[title, default: []].append(t)
        }
        return order.map { PhoneMailGroup(id: "receipts|\($0)", title: $0, threads: buckets[$0] ?? []) }
    }

    private func bySender(_ list: [MailThread], prefix: String) -> [PhoneMailGroup] {
        var order: [String] = []
        var buckets: [String: [MailThread]] = [:]
        var names: [String: String] = [:]
        for t in list.sorted(by: { $0.date > $1.date }) {
            let a = t.fromAddress.lowercased()
            if buckets[a] == nil { order.append(a); names[a] = t.from }
            buckets[a, default: []].append(t)
        }
        return order.map { a in
            let name = (names[a] ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            return PhoneMailGroup(id: "\(prefix)|\(a)", title: name.isEmpty ? a : name, sender: a, threads: buckets[a] ?? [])
        }
    }
}

// MARK: - Views

/// The tabs above the Inbox.
struct PhoneTabChips: View {
    @Binding var tab: PhoneMailTab
    let counts: [PhoneMailTab: Int]
    let showScreener: Bool

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(PhoneMailTab.allCases.filter { $0 != .screener || showScreener }) { t in
                    Button { withAnimation(.snappy) { tab = t } } label: {
                        HStack(spacing: 4) {
                            Image(systemName: t.icon)
                            Text(t.title)
                            if let n = counts[t], n > 0 {
                                Text("\(n)").font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 5).padding(.vertical, 1)
                                    .background(t == .screener ? Color.orange.opacity(0.25) : Color.secondary.opacity(0.18), in: Capsule())
                            }
                        }
                        .font(.subheadline.weight(tab == t ? .semibold : .regular))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(tab == t ? Color.accentColor.opacity(0.18) : Color(uiColor: .secondarySystemBackground), in: Capsule())
                        .foregroundStyle(tab == t ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(tab == t ? .isSelected : [])
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 6)
        }
    }
}

/// The heading over one new sender on the Screener tab: Let In or Keep Out.
struct PhoneScreenerHeader: View {
    @Environment(PhoneModel.self) private var model
    let group: PhoneMailGroup

    var body: some View {
        let calm = PhoneCalm.shared
        let sender = group.sender ?? ""
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 0) {
                Text(group.title).font(.subheadline.weight(.semibold)).foregroundStyle(Color.primary).lineLimit(1)
                if group.title.lowercased() != sender {
                    Text(sender).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            HStack(spacing: 8) {
                Button { withAnimation { calm.letIn(sender) } } label: { Label("Let In", systemImage: "checkmark") }
                    .buttonStyle(.borderedProminent)
                Button { withAnimation { calm.keepOut(sender, model: model) } } label: { Label("Keep Out", systemImage: "xmark") }
                    .buttonStyle(.bordered)
                Menu {
                    if let d = PhoneCalm.domain(of: sender), !PhoneCalm.sharedDomains.contains(d) {
                        Button("Let In Everyone at \(d)") { withAnimation { calm.letIn("@" + d) } }
                        Button("Keep Out Everyone at \(d)") { withAnimation { calm.keepOut("@" + d, model: model) } }
                        Divider()
                    }
                    Button("Let In and Make a VIP") {
                        calm.letIn(sender)
                        if !calm.isVIPSender(sender) { calm.toggleVIP(sender) }
                    }
                } label: { Image(systemName: "ellipsis.circle") }
            }
            .controlSize(.small)
            .font(.caption)
        }
        .textCase(nil)
        .padding(.vertical, 4)
    }
}

/// While mail is held for the next delivery: how much, when, and Deliver Now.
struct PhoneDeliveryBanner: View {
    let count: Int
    let deliver: () -> Void

    var body: some View {
        let next = PhoneCalm.shared.nextDelivery()
        HStack(spacing: 8) {
            Image(systemName: "clock").foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text(count == 1 ? "1 conversation is waiting" : "\(count) conversations are waiting")
                    .font(.subheadline)
                if let next {
                    Text("Next delivery \(next.formatted(date: .omitted, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            Button("Deliver Now", action: deliver)
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
    }
}

/// Long-press a conversation: teach Calm Mail.
struct PhoneCalmMenu: View {
    @Environment(PhoneModel.self) private var model
    let thread: MailThread

    var body: some View {
        let calm = PhoneCalm.shared
        let spam = PhoneSpamFilter.shared
        let sender = thread.fromAddress
        Button { model.complete(thread) } label: { Label("Complete", systemImage: "checkmark.circle") }
        Button { model.setAside(thread) } label: { Label("Set Aside", systemImage: "rectangle.stack") }
        if calm.isTracking(thread.id) {
            Button { calm.stopWaiting(thread.id) } label: { Label("Stop Waiting for Reply", systemImage: "hourglass.badge.minus") }
        } else {
            Button { calm.track(thread) } label: { Label("Wait for Reply", systemImage: "hourglass") }
        }
        if spam.isSuspect(thread) {
            Button { spam.notSpam(thread) } label: { Label("Not Spam (Teach Filter)", systemImage: "checkmark.shield") }
        }
        Button(role: .destructive) { model.spam(thread) } label: { Label("Report Spam", systemImage: "exclamationmark.octagon") }
        Divider()
        if !sender.isEmpty && !thread.lastFromMe {
            Button { calm.toggleVIP(sender) } label: {
                calm.isVIPSender(sender) ? Label("Not a VIP", systemImage: "star.slash") : Label("Make Sender a VIP", systemImage: "star")
            }
            if calm.isNewsletter(thread) {
                Button { calm.markNotNewsletter(sender) } label: { Label("Not a Newsletter", systemImage: "newspaper") }
            } else {
                Button { calm.markNewsletter(sender) } label: { Label("Move Sender to Newsletters", systemImage: "newspaper") }
            }
            if calm.isReceipt(thread) {
                Button { calm.markNotReceipt(sender) } label: { Label("Not a Receipt", systemImage: "bag") }
            } else {
                Button { calm.markReceipt(sender) } label: { Label("Move Sender to Receipts", systemImage: "bag") }
            }
            if calm.screenerOn {
                if calm.isWaiting(thread, sentTo: model.sentToAddresses) {
                    Button { withAnimation { calm.letIn(sender) } } label: { Label("Let Sender In", systemImage: "checkmark.circle") }
                }
                Button(role: .destructive) { withAnimation { calm.keepOut(sender, model: model) } } label: {
                    Label("Keep Sender Out", systemImage: "xmark.circle")
                }
            }
        }
    }
}

// MARK: - Settings → Calm Mail

struct PhoneCalmSettings: View {
    @Environment(PhoneModel.self) private var model
    @State private var calm = PhoneCalm.shared

    var body: some View {
        Form {
            Section {
                Toggle("Keep newsletters out of the Inbox", isOn: Binding(get: { calm.newslettersOut }, set: { calm.setBool("newslettersOutOfInbox", $0) }))
                Toggle("Keep receipts out of the Inbox", isOn: Binding(get: { calm.receiptsOut }, set: { calm.setBool("receiptsOutOfInbox", $0) }))
            } footer: {
                Text("They wait on their own tabs above the Inbox. Ones with an open to-do stay in the Inbox. Long-press a conversation to teach it.")
            }

            Section {
                Toggle("Screen people who've never emailed you",
                       isOn: Binding(get: { calm.screenerOn }, set: { calm.turnScreenerOn($0, inbox: model.inbox) }))
                if calm.screenerOn {
                    entryList("Let in", "screenerLetIn", other: ("Keep Out", { calm.keepOut($0, model: model) }))
                    entryList("Kept out", "screenerKeptOut", other: ("Let In", { calm.letIn($0) }))
                }
            } header: {
                Text("First-time senders")
            } footer: {
                Text("Mail from someone new waits on the Screener tab until you let them in or keep them out. Kept-out mail goes quietly to the archive. People you've written to, Always allowed senders and VIPs are never screened.")
            }

            Section {
                entryList("VIPs", "vipSenders", other: nil, removeTitle: "Not a VIP")
            } header: {
                Text("VIPs")
            } footer: {
                Text("VIPs always come straight to your Inbox, even between deliveries. Long-press one of their conversations to add someone.")
            }

            Section {
                Toggle("Deliver mail at set times", isOn: Binding(get: { calm.batchOn }, set: { calm.setBool("batchOn", $0) }))
                if calm.batchOn {
                    LabeledContent("Today", value: todayTimes)
                }
            } header: {
                Text("Deliveries")
            } footer: {
                Text("New mail waits until the next delivery, the same times as your Mac. Change the times on your Mac (Settings → Inbox → Calm Mail). VIPs aren't held.")
            }

            Section {
                if PhoneSync.shared.service == .off {
                    Text("These choices stay on this iPhone. Turn on Sync To-dos (in Settings) to share them with your Mac.")
                } else {
                    Text("These follow your Mac, through \(PhoneSync.shared.service.title). Changes here go to your Mac too.")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .navigationTitle("Calm Mail")
        .navigationBarTitleDisplayMode(.inline)
    }

    private var todayTimes: String {
        let wd = Calendar.current.component(.weekday, from: Date()) - 1
        let times = calm.schedule[wd].sorted().map { m -> String in
            let d = Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
            return d.formatted(date: .omitted, time: .shortened)
        }
        return times.isEmpty ? "No deliveries" : times.joined(separator: ", ")
    }

    @ViewBuilder
    private func entryList(_ title: String, _ key: String, other: (String, (String) -> Void)?, removeTitle: String = "Remove") -> some View {
        let entries = calm.list(key).sorted()
        if !entries.isEmpty {
            DisclosureGroup("\(title) (\(entries.count))") {
                ForEach(entries, id: \.self) { e in
                    Text(e)
                        .lineLimit(1)
                        .swipeActions {
                            Button(removeTitle, role: .destructive) {
                                if key == "vipSenders" { calm.toggleVIP(e) } else { calm.forgetScreened(e) }
                            }
                            if let other {
                                Button(other.0) { other.1(e) }.tint(.blue)
                            }
                        }
                }
            }
        }
    }
}
