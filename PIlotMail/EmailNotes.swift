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
        let text = MIME.plainText(m.html).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        var block = "\(Self.marker)\n\(m.fromName) · \(m.date.formatted(date: .abbreviated, time: .shortened))\n"
        if let summary = await TaskWriter.summarize(text: Self.withoutQuotedReplies(text), subject: m.subject,
                                                    sender: m.fromName, task: t.title) {
            block += summary + "\n"
        } else {
            // No Apple Intelligence: keep the opening of the email instead.
            block += "“" + Self.opening(of: Self.withoutQuotedReplies(text)) + "”\n"
        }
        let details = Self.keyDetails(in: Self.withoutQuotedReplies(text))
        if !details.isEmpty {
            block += "Copied from the email:\n" + details.map { "- \($0)" }.joined(separator: "\n")
        }

        guard !hasEmailNotes(t) else { return }   // in case it was added meanwhile
        let mine = t.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        t.notes = mine.isEmpty ? block : mine + "\n\n" + block
        model.save()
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
