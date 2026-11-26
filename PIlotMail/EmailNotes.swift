import Foundation

/// Fills a new to-do's notes from the email it came from: a short summary (Apple Intelligence)
/// and the key details copied straight from the email (dates, links, phone numbers, addresses, amounts),
/// so you rarely need to reopen the email and "Break it down" has something to work with.
@MainActor @Observable
final class EmailNotes {
    static let shared = EmailNotes()
    var working: Set<String> = []

    static let marker = "— From the email —"

    func hasEmailNotes(_ t: TodoItem) -> Bool { t.notes.contains(Self.marker) }

    /// Adds the email notes below anything already written. Does nothing if they're already there.
    func fill(_ t: TodoItem, model: AppModel) async {
        guard t.conversationKey != nil, !hasEmailNotes(t), !working.contains(t.id) else { return }
        working.insert(t.id)
        defer { working.remove(t.id) }

        guard let m = await message(for: t, model: model) else { return }
        guard let block = await Self.block(for: m, task: t.title) else { return }

        guard !hasEmailNotes(t) else { return }   // in case it was added meanwhile
        let mine = t.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        t.notes = mine.isEmpty ? block : mine + "\n\n" + block
        model.save()
    }

    /// (5.3) The notes for a to-do made from this email: who and when, what it's about and what they need
    /// from you (Apple Intelligence), the questions and requests in their own words, and the details worth
    /// keeping (dates, links, phone numbers, amounts). nil if the email has no text.
    static func block(for m: MailMessage, task: String) async -> String? {
        let text = MIME.plainText(m.html).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let fresh = withoutQuotedReplies(text)

        var block = "\(marker)\n\(m.fromName) <\(MIME.address(m.from))> · \(m.date.formatted(date: .abbreviated, time: .shortened))\n"
        block += "Subject: \(m.subject)\n"
        if let summary = await TaskWriter.summarize(text: fresh, subject: m.subject, sender: m.fromName, task: task) {
            block += summary + "\n"
        } else {
            // No Apple Intelligence: keep the opening of the email instead.
            block += "“" + opening(of: fresh) + "”\n"
        }
        let asks = asks(in: fresh)
        if !asks.isEmpty {
            block += "What they asked:\n" + asks.map { "- “\($0)”" }.joined(separator: "\n") + "\n"
        }
        let details = keyDetails(in: fresh)
        if !details.isEmpty {
            block += "Copied from the email:\n" + details.map { "- \($0)" }.joined(separator: "\n")
        }
        return block.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Questions and requests, word for word (at most 4): sentences ending in "?" or starting like a request.
    static func asks(in text: String) -> [String] {
        let starts = ["please", "could you", "can you", "would you", "will you", "let me know", "i need", "we need",
                      "i'd like you", "kindly", "make sure", "don't forget", "remember to", "send me", "send us"]
        var out: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: [.bySentences, .localized]) { s, _, _, stop in
            guard let s else { return }
            let t = s.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard t.count >= 12, t.count <= 240 else { return }
            let low = t.lowercased()
            if t.hasSuffix("?") || starts.contains(where: { low.hasPrefix($0) }) || low.contains(" please ") {
                if !out.contains(t) { out.append(t) }
                if out.count >= 4 { stop = true }
            }
        }
        return out
    }

    /// The message the to-do was made from (or the newest one in its conversation), loading it if needed.
    private func message(for t: TodoItem, model: AppModel) async -> MailMessage? {
        guard let key = t.conversationKey else { return nil }
        var msgs = model.messageCache[key] ?? MessageCache.load(key)
        if msgs == nil || msgs!.isEmpty {
            msgs = await model.downloadMessagesFor(key: key)
        }
        guard let msgs, !msgs.isEmpty else { return nil }
        return msgs.first { $0.id == t.messageID } ?? msgs.last
    }

    // MARK: Plain-text helpers (no AI needed)

    /// Drops the quoted earlier messages ("On Tue, Sam wrote:" and "> " lines) so we only look at what's new.
    static func withoutQuotedReplies(_ text: String) -> String {
        var out: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let l = line.trimmingCharacters(in: .whitespaces)
            if l.hasPrefix(">") { continue }
            if (l.hasPrefix("On ") && l.hasSuffix("wrote:")) || l.hasPrefix("-----Original Message") || l.hasPrefix("From: ") && out.count > 3 { break }
            out.append(line)
        }
        let s = out.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? text : s
    }

    static func opening(of text: String) -> String {
        let flat = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        return flat.count > 400 ? String(flat.prefix(400)) + "…" : flat
    }

    /// Dates, links, phone numbers, addresses and money amounts, exactly as written in the email.
    static func keyDetails(in text: String) -> [String] {
        var found: [String] = []
        func add(_ s: String) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !t.isEmpty, !found.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) else { return }
            found.append(t)
        }
        let ns = text as NSString
        let types: NSTextCheckingResult.CheckingType = [.date, .link, .phoneNumber, .address]
        if let detector = try? NSDataDetector(types: types.rawValue) {
            for m in detector.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: m.range)
                switch m.resultType {
                case .link:
                    // Skip tracking and unsubscribe links, and mailto: links.
                    guard let url = m.url, url.scheme?.hasPrefix("http") == true else { continue }
                    let s = url.absoluteString.lowercased()
                    if s.contains("unsubscribe") || s.contains("list-manage") || s.contains("click.") || s.count > 160 { continue }
                    add(url.absoluteString)
                case .date:
                    // Only dates written with a day or time, not words like "today".
                    if raw.rangeOfCharacter(from: .decimalDigits) != nil || raw.count > 6 { add("📅 " + raw) }
                case .phoneNumber: add("📞 " + raw)
                case .address: add("📍 " + raw.replacingOccurrences(of: "\n", with: ", "))
                default: break
                }
            }
        }
        if let money = try? NSRegularExpression(pattern: "(?:[$€£]\\s?\\d[\\d,]*(?:\\.\\d{2})?|\\d[\\d,]*(?:\\.\\d{2})?\\s?(?:USD|EUR|GBP|dollars))") {
            for m in money.matches(in: text, range: NSRange(location: 0, length: ns.length)) { add("💵 " + ns.substring(with: m.range)) }
        }
        return Array(found.prefix(12))
    }
}
