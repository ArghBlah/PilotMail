import SwiftUI

// MARK: - People you write to (for address suggestions in Compose)
//
// Learns from three places: everyone you send to from Pilot Mail (counts the most), the To/Cc of messages
// you sent that Pilot Mail has downloaded, and people who've written to you. Saved on this Mac only.

struct Contact: Codable, Hashable, Identifiable {
    var id: String { address }
    var name: String
    let address: String
    var sent = 0             // times you wrote to them
    var received = 0         // times they wrote to you
    var last = Date.distantPast
    /// Writing to someone matters more than hearing from them; recent counts a little extra.
    var score: Double {
        let recency = max(0, 30 - Date().timeIntervalSince(last) / 86400) / 30   // 1 today … 0 after a month
        return Double(sent) * 3 + Double(received) * 0.5 + recency * 2
    }
}

@MainActor
final class ContactBook {
    static let shared = ContactBook()
    private var people: [String: Contact] = [:]
    /// Messages already counted (remembered between launches, so nobody gets counted twice).
    /// Kept in the order they were counted, so trimming drops the oldest (not a random handful,
    /// which would get counted again).
    private var harvestOrder = UserDefaults.standard.stringArray(forKey: "contactHarvested") ?? []
    private lazy var harvested = Set(harvestOrder)
    private let key = "contactBook"

    private func markHarvested(_ id: String) -> Bool {
        guard harvested.insert(id).inserted else { return false }
        harvestOrder.append(id)
        return true
    }

    private func saveHarvested() {
        if harvestOrder.count > 20000 {
            let drop = harvestOrder.prefix(harvestOrder.count - 20000)
            harvested.subtract(drop)
            harvestOrder.removeFirst(drop.count)
        }
        UserDefaults.standard.set(harvestOrder, forKey: "contactHarvested")
    }

    /// People you removed from suggestions. They only come back if you write to them again.
    private var forgotten: [String: Date] = UserDefaults.standard.dictionary(forKey: "contactForgotten") as? [String: Date] ?? [:]

    func forget(_ address: String) {
        let a = address.lowercased()
        forgotten[a] = Date()
        people[a] = nil
        UserDefaults.standard.set(forgotten, forKey: "contactForgotten")
        persist()
    }

    private init() {
        if let d = UserDefaults.standard.data(forKey: key), let list = try? JSONDecoder().decode([Contact].self, from: d) {
            for c in list { people[c.address] = c }
        }
    }

    private func persist() {
        // Keep the 1,500 most useful so it stays small.
        let keep = people.values.sorted { $0.score > $1.score }.prefix(1500)
        if let d = try? JSONEncoder().encode(Array(keep)) { UserDefaults.standard.set(d, forKey: key) }
    }

    /// (5.1) You have written to them at least once (the spam filter never suspects these).
    func hasWritten(to address: String) -> Bool { (people[address.lowercased()]?.sent ?? 0) > 0 }
    /// (5.3) What Pilot Mail knows about someone (nil if nothing).
    func contact(_ address: String) -> Contact? { people[address.lowercased()] }

    private func bump(_ name: String, _ address: String, sent: Bool, at: Date) {
        let a = address.lowercased().trimmingCharacters(in: .whitespaces)
        guard a.contains("@"), !a.contains("noreply"), !a.contains("no-reply"), !a.hasPrefix("notifications@") else { return }
        // Removed from suggestions: stays gone unless you write to them again after removing them.
        if let f = forgotten[a] {
            guard sent, at > f else { return }
            forgotten[a] = nil
            UserDefaults.standard.set(forgotten, forKey: "contactForgotten")
        }
        var c = people[a] ?? Contact(name: "", address: a)
        if !name.isEmpty && name.lowercased() != a { c.name = name }
        if sent { c.sent += 1 } else { c.received += 1 }
        c.last = max(c.last, at)
        people[a] = c
    }

    /// Once: takes your own name off other people's addresses (saved before 4.7.1). Your names are the ones on
    /// messages you sent. Your other addresses (like a work address with your name in it) keep it.
    /// The right name comes back the next time that person's mail is read.
    private func repairMyName(_ model: AppModel, mine: Set<String>) -> Bool {
        let flag = "contactNamesRepaired471"
        guard !UserDefaults.standard.bool(forKey: flag) else { return false }
        var myNames = Set<String>()
        for msgs in model.messageCache.values {
            for m in msgs where mine.contains(MIME.address(m.from).lowercased()) && !m.fromName.isEmpty {
                myNames.insert(m.fromName.lowercased())
            }
        }
        for t in model.inboxThreads where t.lastFromMe && !t.from.isEmpty { myNames.insert(t.from.lowercased()) }
        guard !myNames.isEmpty else { return false }      // nothing to go on yet: try again next time
        var changed = false
        for (a, c) in people where myNames.contains(c.name.lowercased()) && !mine.contains(a) {
            // Keep it on addresses that are clearly yours too (e.g. erik.sebellin-ross@work.com).
            let words = c.name.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "-" }).filter { $0.count >= 4 }
            if words.contains(where: { a.contains($0) }) { continue }
            people[a]?.name = ""
            changed = true
        }
        UserDefaults.standard.set(true, forKey: flag)
        return changed
    }

    /// Called when you send: To, Cc and Bcc all count.
    func recordSent(_ fields: [String]) {
        for f in fields { for (n, a) in Self.split(f) { bump(n, a, sent: true, at: Date()) } }
        persist()
    }

    /// Looks through downloaded mail once per message. Cheap enough to run whenever Compose opens.
    func harvest(_ model: AppModel) {
        let mine = Set(model.accounts.map { $0.email.lowercased() })
        var changed = false
        for msgs in model.messageCache.values {
            for m in msgs where markHarvested(m.id) {
                let from = MIME.address(m.from).lowercased()
                if mine.contains(from) {
                    for (n, a) in Self.split(m.to) + Self.split(m.cc) where !mine.contains(a.lowercased()) {
                        bump(n, a, sent: true, at: m.date)
                    }
                } else if !from.isEmpty {
                    bump(m.fromName, from, sent: false, at: m.date)
                }
                changed = true
            }
        }
        // People who wrote to you recently, from the inbox list (newsletters left out).
        // The list's name is whoever sent the newest message: when that was you, it's your name, not theirs,
        // so the address is learned without a name (4.7.1; it used to label other people with your name).
        for t in model.inboxThreads where t.unsubscribe.isEmpty && !t.fromAddress.isEmpty && !mine.contains(t.fromAddress) {
            let k = "t|\(t.id)|\(t.messageCount)"
            if markHarvested(k) { bump(t.lastFromMe ? "" : t.from, t.fromAddress, sent: false, at: t.date); changed = true }
        }
        if repairMyName(model, mine: mine) { changed = true }
        if changed {
            persist()
            saveHarvested()
        }
    }

    /// Best matches for what you've typed so far. Empty text gives the people you write to most.
    func suggestions(for typed: String, excluding: Set<String>, limit: Int = 6) -> [Contact] {
        let q = typed.lowercased().trimmingCharacters(in: .whitespaces)
        let pool = people.values.filter { !excluding.contains($0.address) }
        guard !q.isEmpty else {
            return Array(pool.filter { $0.sent > 0 }.sorted { $0.score > $1.score }.prefix(limit))
        }
        func rank(_ c: Contact) -> Int? {
            let name = c.name.lowercased(), addr = c.address
            if addr.hasPrefix(q) || name.hasPrefix(q) { return 0 }
            if name.split(separator: " ").contains(where: { $0.hasPrefix(q) }) { return 1 }
            if addr.split(whereSeparator: { "@._-".contains($0) }).contains(where: { $0.hasPrefix(q) }) { return 2 }
            if addr.contains(q) || name.contains(q) { return 3 }
            return nil
        }
        return pool.compactMap { c in rank(c).map { (c, $0) } }
            .sorted { ($0.1, -$0.0.score) < ($1.1, -$1.0.score) }
            .prefix(limit).map(\.0)
    }

    /// "Sam Lee <sam@x.com>, pat@y.com" → [("Sam Lee", "sam@x.com"), ("", "pat@y.com")]. Commas inside quotes are kept.
    static func split(_ field: String) -> [(String, String)] {
        var parts: [String] = [], cur = "", quoted = false
        for ch in field {
            if ch == "\"" { quoted.toggle() }
            if (ch == "," || ch == ";") && !quoted { parts.append(cur); cur = "" } else { cur.append(ch) }
        }
        parts.append(cur)
        return parts.compactMap { p in
            let s = p.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty else { return nil }
            let a = MIME.address(s)
            guard a.contains("@") else { return nil }
            let n = MIME.displayName(s)
            return (n == s ? "" : n, a)
        }
    }

    /// How a chosen person is written into the field. (Commas in names are dropped, since commas separate people.)
    static func formatted(_ c: Contact) -> String {
        let name = c.name.replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "\"", with: "")
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? c.address : "\(name) <\(c.address)>"
    }
}

/// The list that drops down under To / Cc / Bcc while you type.
struct AddressSuggestions: View {
    let items: [Contact]
    let highlighted: Int              // -1 while you're just typing
    let pick: (Contact) -> Void
    var forget: (Contact) -> Void = { _ in }
    @State private var hovering: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { i, c in
                HStack(spacing: 8) {
                    Button { pick(c) } label: {
                        HStack(spacing: 8) {
                            Circle().fill(Color.accentColor.opacity(0.18)).frame(width: 22, height: 22)
                                .overlay(Text(String((c.name.isEmpty ? c.address : c.name).prefix(1)).uppercased())
                                    .font(.caption.bold()).foregroundStyle(Color.accentColor))
                            VStack(alignment: .leading, spacing: 0) {
                                Text(c.name.isEmpty ? c.address : c.name).lineLimit(1)
                                if !c.name.isEmpty { Text(c.address).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                            }
                            Spacer(minLength: 8)
                            if c.sent > 0 {
                                Text("wrote \(c.sent)×").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if hovering == c.id || i == highlighted {
                        Button { forget(c) } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain)
                            .help("Remove from suggestions (or press Delete when it's highlighted)")
                    }
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(i == highlighted ? Color.accentColor.opacity(0.16) : .clear)
                .onHover { hovering = $0 ? c.id : (hovering == c.id ? nil : hovering) }
            }
            Text(highlighted >= 0 ? "Return or Tab to add · Delete to remove from suggestions · Esc to close"
                                  : "Return or Tab adds the first · ↓ to choose · Esc to close")
                .font(.caption2).foregroundStyle(.tertiary)
                .padding(.horizontal, 10).padding(.vertical, 4)
        }
        .frame(width: 400, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .shadow(color: .black.opacity(0.15), radius: 8, y: 3)
    }
}
