import Foundation

// MARK: - Bayesian Spam Filter Core (Cross-platform, shared by macOS & iOS)
//
// Robinson's method with Fisher's chi-square combining (as in SpamBayes).
// Pure Foundation: tokenization, scoring, incremental learning, pruning, and atomic disk persistence.

@MainActor
final class BayesianSpamEngine {
    static let minimum = 15
    static let cutoff = 0.90

    struct Store: Codable {
        var spam: [String: Int] = [:]
        var ham: [String: Int] = [:]
        var nSpam = 0
        var nHam = 0
        var learned: [String: Bool] = [:]     // thread id → learned as spam (true) or real mail (false)
        var order: [String] = []              // learned ids, oldest first, for trimming
    }

    private(set) var store = Store()
    private var savePending = false
    private let fileURL: URL
    private static let io = DispatchQueue(label: "PilotMail.spamfilter", qos: .utility)

    var spamCount: Int { store.nSpam }
    var hamCount: Int { store.nHam }
    var ready: Bool { store.nSpam >= Self.minimum && store.nHam >= Self.minimum }

    init(filename: String = "spamfilter.json") {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.fileURL = dir.appendingPathComponent(filename)
        if let data = try? Data(contentsOf: fileURL),
           let s = try? JSONDecoder().decode(Store.self, from: data) {
            store = s
        }
    }

    func learnedStatus(for id: String) -> Bool? { store.learned[id] }

    // MARK: Words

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
            if let d = LinkGuardCore.domain(of: a) {
                out.insert("d:" + d)
                let parts = d.split(separator: ".")
                if parts.count > 2 { out.insert("d:" + parts.suffix(2).joined(separator: ".")) }
            }
        } else {
            out.insert("f:none")
        }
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

    private static func chi2Q(_ x2: Double, _ v: Int) -> Double {
        let m = x2 / 2
        var term = exp(-m), sum = term
        if v > 2 { for i in 1..<(v / 2) { term *= m / Double(i); sum += term } }
        return min(sum, 1)
    }

    // MARK: Learning

    @discardableResult
    func learn(_ threads: [MailThread], spam: Bool) -> [String] {
        var changedIDs: [String] = []
        for t in threads {
            if let was = store.learned[t.id] {
                if was == spam { continue }
                add(t, spam: was, by: -1)
            } else {
                store.order.append(t.id)
            }
            add(t, spam: spam, by: 1)
            store.learned[t.id] = spam
            changedIDs.append(t.id)
        }
        guard !changedIDs.isEmpty else { return [] }
        trim()
        saveSoon()
        return changedIDs
    }

    private func add(_ t: MailThread, spam: Bool, by d: Int) {
        for w in Self.tokens(t) {
            if spam {
                store.spam[w] = max(0, (store.spam[w] ?? 0) + d)
                if store.spam[w] == 0 { store.spam[w] = nil }
            } else {
                store.ham[w] = max(0, (store.ham[w] ?? 0) + d)
                if store.ham[w] == 0 { store.ham[w] = nil }
            }
        }
        if spam { store.nSpam = max(0, store.nSpam + d) } else { store.nHam = max(0, store.nHam + d) }
    }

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
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2), tolerance: .seconds(0.5))
            guard let self else { return }
            self.savePending = false
            let s = self.store
            let url = self.fileURL
            Self.io.async {
                if let data = try? JSONEncoder().encode(s) { try? data.write(to: url, options: .atomic) }
            }
        }
    }

    func forgetEverything() {
        store = Store()
        let url = fileURL
        Self.io.async { try? FileManager.default.removeItem(at: url) }
    }
}
