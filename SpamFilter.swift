import SwiftUI
import AppKit

// MARK: - A spam filter that learns from you (5.1)
//
// The classic "Bayesian" filter: it counts which words turn up in spam and which turn up in your real mail,
// then scores new mail by its most telling words (Robinson's method with Fisher's chi-square combining, as in
// SpamBayes). Everything stays on your Mac.
//
// It learns from: your Spam folder (Gmail's and iCloud's own decisions too), mail you report as spam,
// mail you rescue from Spam or mark "Not spam", and mail you handle as real (complete, set aside, remind,
// reply to). It never moves or deletes anything by itself: mail it suspects gets a "Probably spam" badge,
// and you decide with one click.
//
// It never suspects: always-allowed senders, VIPs, people you've written to, and conversations where you
// wrote last.

@MainActor @Observable
final class SpamFilter {
    static let shared = SpamFilter()

    var enabled: Bool { didSet { UserDefaults.standard.set(enabled, forKey: "spamFilterOn"); if !enabled { flagged = [] } } }
    /// Conversations (thread ids) that look like spam right now.
    private(set) var flagged: Set<String> = []
    private(set) var spamCount = 0
    private(set) var hamCount = 0
    var learning = false

    /// Needs this many of each before it suspects anything.
    static let minimum = 15
    /// How sure before the badge appears (0 to 1). SpamBayes uses 0.90.
    static let cutoff = 0.90

    var ready: Bool { spamCount >= Self.minimum && hamCount >= Self.minimum }

    private struct Store: Codable {
        var spam: [String: Int] = [:]
        var ham: [String: Int] = [:]
        var nSpam = 0
        var nHam = 0
        var learned: [String: Bool] = [:]     // thread id → learned as spam (true) or real mail (false)
        var order: [String] = []              // learned ids, oldest first, for trimming
    }

    @ObservationIgnored private var store = Store()
    @ObservationIgnored private var savePending = false
    @ObservationIgnored private var lastSpamCheck = Date.distantPast
    private static let io = DispatchQueue(label: "PilotMail.spamfilter", qos: .utility)

    private static let file: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("spamfilter.json")
    }()

    private init() {
        enabled = UserDefaults.standard.object(forKey: "spamFilterOn") as? Bool ?? true
        if let data = try? Data(contentsOf: Self.file), let s = try? JSONDecoder().decode(Store.self, from: data) {
            store = s
        }
        spamCount = store.nSpam
        hamCount = store.nHam
    }

    // MARK: Words

    /// The words of a conversation, plus a few markers: who sent it, their domain, and words from the
    /// subject counted separately (spam subjects have their own style).
    static func tokens(_ t: MailThread) -> Set<String> {
        var out = Set<String>()
        func words(_ s: String, prefix: String) {
            var current = ""
            func flush() {
                if current.count >= 3 && current.count <= 24 {
                    out.insert(prefix + (current.allSatisfy(\.isNumber) ? "#num\(min(current.count, 6))" : current))
                }
                current = ""
            }
            for ch in s.lowercased() {
                if ch.isLetter || ch.isNumber || ch == "$" || ch == "%" || ch == "'" { current.append(ch) } else { flush() }
            }
            flush()
        }
        words(t.subject, prefix: "s:")
        words(t.snippet, prefix: "")
        words(t.from, prefix: "n:")
        let a = t.fromAddress.lowercased()
        if !a.isEmpty {
            out.insert("f:" + a)
            if let d = SenderRules.domain(of: a) {
                out.insert("d:" + d)
                // The main part of the domain too (mail.deals.example → deals.example).
                let parts = d.split(separator: ".")
                if parts.count > 2 { out.insert("d:" + parts.suffix(2).joined(separator: ".")) }
            }
        } else {
            out.insert("f:none")
        }
        // Shouting subjects, and lots of exclamation marks.
        let letters = t.subject.filter(\.isLetter)
        if letters.count >= 8 && letters.filter(\.isUppercase).count * 10 >= letters.count * 7 { out.insert("x:caps") }
        if t.subject.filter({ $0 == "!" }).count >= 2 { out.insert("x:bang") }
        if !t.unsubscribe.isEmpty { out.insert("x:listmail") }
        return out
    }

    // MARK: Scoring

    /// 0 (real mail) to 1 (spam).
    func score(_ t: MailThread) -> Double {
        let nS = Double(max(store.nSpam, 1)), nH = Double(max(store.nHam, 1))
        var probs: [Double] = []
        for w in Self.tokens(t) {
            let s = Double(store.spam[w] ?? 0), h = Double(store.ham[w] ?? 0)
            let n = s + h
            guard n > 0 else { continue }
            let sr = s / nS, hr = h / nH
            let p = sr / (sr + hr)
            // Robinson: words seen only a few times lean toward "don't know" (0.5).
            let f = (0.45 * 0.5 + n * p) / (0.45 + n)
            if abs(f - 0.5) >= 0.1 { probs.append(min(max(f, 0.0001), 0.9999)) }
        }
        guard !probs.isEmpty else { return 0.5 }
        probs.sort { abs($0 - 0.5) > abs($1 - 0.5) }
        let used = probs.prefix(30)
        let n = used.count
        let spamminess = 1 - Self.chi2Q(-2 * used.reduce(0) { $0 + log(1 - $1) }, 2 * n)
        let hamminess = 1 - Self.chi2Q(-2 * used.reduce(0) { $0 + log($1) }, 2 * n)
        return (spamminess - hamminess + 1) / 2
    }

    /// Chance of a chi-square value at least this big, with `v` (even) degrees of freedom.
    private static func chi2Q(_ x2: Double, _ v: Int) -> Double {
        let m = x2 / 2
        var term = exp(-m), sum = term
        if v > 2 { for i in 1..<(v / 2) { term *= m / Double(i); sum += term } }
        return min(sum, 1)
    }

    /// Mail that is never suspected.
    private func trusted(_ t: MailThread) -> Bool {
        let a = t.fromAddress
        return t.lastFromMe || SenderRules.shared.isAllowed(a) || CalmMail.shared.isVIPSender(a)
            || ContactBook.shared.hasWritten(to: a) || store.learned[t.id] == false
    }

    /// Looks over a freshly loaded inbox and updates the "Probably spam" badges for it.
    func review(_ threads: [MailThread]) {
        guard enabled, ready else { if !flagged.isEmpty { flagged = [] }; return }
        var next = flagged
        for t in threads {
            if !trusted(t) && score(t) >= Self.cutoff { next.insert(t.id) } else { next.remove(t.id) }
        }
        if next != flagged { flagged = next }
    }

    func isSuspect(_ c: Conversation) -> Bool {
        enabled && c.threads.contains { flagged.contains($0.id) }
    }

    // MARK: Learning

    func learn(_ threads: [MailThread], spam: Bool) {
        var changed = false
        for t in threads {
            if let was = store.learned[t.id] {
                if was == spam { continue }
                add(t, spam: was, by: -1)                      // you changed your mind: undo the old lesson
            } else {
                store.order.append(t.id)
            }
            add(t, spam: spam, by: 1)
            store.learned[t.id] = spam
            if !spam { flagged.remove(t.id) }
            changed = true
        }
        guard changed else { return }
        trim()
        spamCount = store.nSpam
        hamCount = store.nHam
        saveSoon()
    }

    /// Real mail you handled (completed, set aside, reminded, replied to). Only learned if it isn't
    /// already known, so it never overrides your "this is spam".
    func learnHandled(_ threads: [MailThread]) {
        let fresh = threads.filter { store.learned[$0.id] == nil && !flagged.contains($0.id) }
        if !fresh.isEmpty { learn(fresh, spam: false) }
    }

    func notSpam(_ c: Conversation) { learn(c.threads, spam: false) }

    private func add(_ t: MailThread, spam: Bool, by d: Int) {
        for w in Self.tokens(t) {
            if spam { store.spam[w] = max(0, (store.spam[w] ?? 0) + d); if store.spam[w] == 0 { store.spam[w] = nil } }
            else { store.ham[w] = max(0, (store.ham[w] ?? 0) + d); if store.ham[w] == 0 { store.ham[w] = nil } }
        }
        if spam { store.nSpam = max(0, store.nSpam + d) } else { store.nHam = max(0, store.nHam + d) }
    }

    /// Keeps the memory small: the list of learned conversations stops at 6,000, and when there are more than
    /// 60,000 words, ones seen only once go.
    private func trim() {
        if store.order.count > 6_000 {
            let drop = store.order.count - 6_000
            for id in store.order.prefix(drop) { store.learned[id] = nil }
            store.order.removeFirst(drop)
        }
        if store.spam.count + store.ham.count > 60_000 {
            store.spam = store.spam.filter { $0.value > 1 }
            store.ham = store.ham.filter { $0.value > 1 }
        }
    }

    private func saveSoon() {
        guard !savePending else { return }
        savePending = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2), tolerance: .seconds(0.5))
            savePending = false
            let s = store
            let url = Self.file
            Self.io.async {
                if let data = try? JSONEncoder().encode(s) { try? data.write(to: url, options: .atomic) }
            }
        }
    }

    func forgetEverything() {
        store = Store()
        flagged = []
        spamCount = 0
        hamCount = 0
        let url = Self.file
        Self.io.async { try? FileManager.default.removeItem(at: url) }
        UserDefaults.standard.set(false, forKey: "spamFilterSeeded")
    }

    // MARK: Learning from your mailboxes

    /// The first time: up to 200 conversations from each account's Spam folder, and your inbox and sent mail
    /// as real mail. Afterwards, every half hour, whatever is new in Spam.
    func keepLearning(_ model: AppModel) async {
        guard enabled, !learning else { return }
        let seeded = UserDefaults.standard.bool(forKey: "spamFilterSeeded")
        guard !seeded || Date().timeIntervalSince(lastSpamCheck) > 1_800 else { return }
        lastSpamCheck = Date()
        learning = true
        defer { learning = false }
        for a in model.accounts {
            guard let svc = model.mail(a.email),
                  let spam = try? await svc.threads(labelID: "SPAM", query: nil, max: seeded ? 40 : 200) else { continue }
            learn(spam.filter { store.learned[$0.id] == nil && !SenderRules.shared.isAllowed($0.fromAddress) }, spam: true)
        }
        if !seeded {
            let real = (model.inboxThreads + model.sentThreads).filter {
                !SenderRules.shared.isBlocked($0.fromAddress) && store.learned[$0.id] == nil
            }
            learn(real, spam: false)
            UserDefaults.standard.set(true, forKey: "spamFilterSeeded")
        }
        review(model.inboxThreads)
    }
}

// MARK: - Badge, banner and menu items

/// "Probably spam" under a conversation in the list.
struct SpamChip: View {
    let conversation: Conversation
    @State private var filter = SpamFilter.shared

    var body: some View {
        if filter.isSuspect(conversation) {
            Chip(text: "Probably spam", color: .brown, icon: "exclamationmark.octagon")
                .help("Pilot Mail's spam filter thinks so. Right-click to say yes or no; it learns from your answer.")
        }
    }
}

/// Above an open conversation that looks like spam.
struct SpamBanner: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    @State private var filter = SpamFilter.shared

    var body: some View {
        if filter.isSuspect(conversation) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.brown)
                Text("This looks like spam. Don't click links or open attachments unless you're sure it's real.")
                Spacer(minLength: 0)
                Button("It's Spam") { Task { await model.spam(conversation) } }.controlSize(.small)
                Button("It's Fine") { filter.notSpam(conversation) }.controlSize(.small)
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.brown.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// "Not Spam" in the right-click menu, for conversations the filter suspects.
struct SpamMenuItems: View {
    let conversation: Conversation
    @State private var filter = SpamFilter.shared

    var body: some View {
        if filter.isSuspect(conversation) {
            Button("Not Spam (Teach the Filter)") { filter.notSpam(conversation) }
        }
    }
}

/// Settings → Blocked & Allowed → Learning spam filter.
struct SpamFilterSection: View {
    @Environment(AppModel.self) private var model
    @State private var filter = SpamFilter.shared

    var body: some View {
        @Bindable var filter = filter
        Section("Learning spam filter") {
            Toggle("Mark mail that looks like spam", isOn: $filter.enabled)
            Text("Learns from your Spam folder and from what you report, right here on your Mac. It never moves or deletes anything itself: suspicious mail gets a “Probably spam” badge and you decide.")
                .font(.caption).foregroundStyle(.secondary)
            if filter.enabled {
                HStack {
                    if filter.learning {
                        ProgressView().controlSize(.small)
                        Text("Learning from your Spam folders…")
                    } else if filter.ready {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Learned from \(filter.spamCount) spam and \(filter.hamCount) real emails.")
                    } else {
                        Image(systemName: "hourglass").foregroundStyle(.orange)
                        Text("Still learning: \(filter.spamCount) spam and \(filter.hamCount) real emails so far. It starts marking mail at \(SpamFilter.minimum) of each.")
                    }
                    Spacer()
                }
                .font(.callout)
                HStack {
                    Button("Forget Everything It Learned…") { askToForget() }
                    Spacer()
                }
            }
        }
    }

    /// A plain macOS alert, a moment after the click (no dialogs attached to rows of a form).
    private func askToForget() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let alert = NSAlert()
            alert.messageText = "Forget everything the spam filter learned?"
            alert.informativeText = "It will learn again from your Spam folders and inbox."
            alert.addButton(withTitle: "Forget and Start Over")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                filter.forgetEverything()
                await filter.keepLearning(model)
            }
        }
    }
}
