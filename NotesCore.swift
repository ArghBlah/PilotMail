import Foundation

// MARK: - Notes to yourself (9.3 / iPhone 5.2)
//
// Emails from your own addresses (default: eriksr@gmail.com, erik@sebellin-ross.com) addressed only to your
// own accounts leave the Inbox and appear in Notes.
// If the subject (or first body line) starts with "to do" or "calendar", Pilot Mail creates the to-do or
// calendar event (default: Apple Calendar → iCloud › Work) and archives the email.
// Shared by both macOS and iOS targets.

struct SelfNoteRules {
    static let addressesKey = "selfNoteAddresses"
    static let enabledKey = "selfNotesOn"
    static let calendarTitleKey = "selfNoteCalendarTitle"
    static let calendarSourceKey = "selfNoteCalendarSource"
    static let logKey = "selfNoteLog"
    static let handledKey = "selfNoteHandledIDs"
    static let doneLabelName = "Pilot/Note Done"

    static let defaultAddresses = ["eriksr@gmail.com", "erik@sebellin-ross.com"]
    static let defaultCalendarTitle = "Work"
    static let defaultCalendarSource = "iCloud"

    static var isOn: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    static var addresses: [String] {
        get {
            let saved = UserDefaults.standard.stringArray(forKey: addressesKey)
            let raw = (saved?.isEmpty == false) ? saved! : defaultAddresses
            return raw.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { $0.contains("@") }
        }
        set {
            let clean = Array(Set(newValue.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { $0.contains("@") })).sorted()
            UserDefaults.standard.set(clean, forKey: addressesKey)
        }
    }

    static var addressSet: Set<String> { Set(addresses) }

    static var calendarTitle: String {
        get { UserDefaults.standard.string(forKey: calendarTitleKey) ?? defaultCalendarTitle }
        set { UserDefaults.standard.set(newValue, forKey: calendarTitleKey) }
    }

    static var calendarSource: String {
        get { UserDefaults.standard.string(forKey: calendarSourceKey) ?? defaultCalendarSource }
        set { UserDefaults.standard.set(newValue, forKey: calendarSourceKey) }
    }

    /// True when the email is from one of your note addresses and every recipient is one of your own accounts.
    static func isNote(_ t: MailThread, myAccounts: Set<String>) -> Bool {
        guard isOn else { return false }
        let sender = ((t.senderAddress?.isEmpty == false ? t.senderAddress : nil) ?? t.fromAddress).lowercased()
        guard addressSet.contains(sender) else { return false }
        let recips = (t.recipients ?? []).map { $0.lowercased() }.filter { $0.contains("@") }
        guard !recips.isEmpty else { return false }
        let allowed = Set(myAccounts.map { $0.lowercased() }).union(addressSet)
        return recips.allSatisfy { allowed.contains($0) }
    }
}

enum NoteCommand: Equatable, Sendable {
    case todo(String)
    case calendar(String)
    case plain
}

struct ParsedNoteWhen: Equatable, Sendable {
    let start: Date
    let end: Date
    let allDay: Bool
    let range: Range<String.Index>
}

struct NoteLogEntry: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    let date: Date
    let subject: String
    let kind: String          // "todo" or "calendar"
    let itemID: String        // todo.id or calendar event marker
    let threadKey: String     // account|threadID
    let summary: String
}

enum NoteParser {
    static let eventMarker = "pilot-note:"

    /// Reads "to do" / "todo" / "to-do" or "calendar" from the subject (or first non-empty body line if subject is empty).
    static func command(subject: String, body: String) -> NoteCommand {
        let cleanSubject = subject.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasRealSubject = !cleanSubject.isEmpty && cleanSubject.lowercased() != "(no subject)"
        let bodyLines = body.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let firstLine = hasRealSubject ? cleanSubject : (bodyLines.first ?? "")
        let fallbackRest = hasRealSubject ? (bodyLines.first ?? "") : (bodyLines.dropFirst().first ?? "")

        if let rest = stripPrefix(#"^\s*to[\s-]?do\b[\s:,\-–—]*"#, from: firstLine) {
            return .todo(rest.isEmpty ? fallbackRest : rest)
        }
        if let rest = stripPrefix(#"^\s*calendar\b[\s:,\-–—]*"#, from: firstLine) {
            return .calendar(rest.isEmpty ? fallbackRest : rest)
        }
        return .plain
    }

    private static func stripPrefix(_ pattern: String, from text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let range = Range(m.range, in: text) else { return nil }
        return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Detects a date/time in natural text using NSDataDetector.
    static func when(in text: String) -> ParsedNoteWhen? {
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        let ns = text as NSString
        let matches = det.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard let m = matches.first, let start = m.date, let range = Range(m.range, in: text) else { return nil }
        let matchedText = String(text[range]).lowercased()
        let hasTime = matchedText.range(of: #"(\d{1,2}\s*:\s*\d{2}|\d{1,2}\s*(am|pm)\b|\bnoon\b|\bmidnight\b|o'clock)"#,
                                        options: .regularExpression) != nil
        let duration = m.duration > 0 ? m.duration : 3600
        let end = start.addingTimeInterval(duration)
        return ParsedNoteWhen(start: start, end: end, allDay: !hasTime, range: range)
    }

    /// Detects "at <Place>" / "@ <Place>" (ignoring clock times like "at 3pm") or an address.
    static func location(in text: String) -> (value: String, range: Range<String.Index>)? {
        if let regex = try? NSRegularExpression(pattern: #"(?i)(?:\bat\s+|@\s*)([A-Za-z0-9][^,\n;.!?]{1,60})"#) {
            let ns = text as NSString
            for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                guard let fullRange = Range(m.range, in: text),
                      let valRange = Range(m.range(at: 1), in: text) else { continue }
                let candidate = String(text[valRange]).trimmingCharacters(in: .whitespacesAndNewlines)
                // Skip if it looks like a clock time ("3pm", "10:30", "noon", "midnight").
                if candidate.range(of: #"^(?i)(\d{1,2}(:\d{2})?\s*(am|pm)?|noon|midnight)\b"#, options: .regularExpression) != nil {
                    continue
                }
                if !candidate.isEmpty {
                    return (candidate, fullRange)
                }
            }
        }
        if let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.address.rawValue) {
            let ns = text as NSString
            if let m = det.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
               let range = Range(m.range, in: text) {
                let addr = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !addr.isEmpty { return (addr, range) }
            }
        }
        return nil
    }

    /// Extracts #tag and +project tokens from text.
    static func tagsAndProject(in text: String) -> (tags: [String], project: String?) {
        var tags: [String] = []
        var project: String?
        if let tagRegex = try? NSRegularExpression(pattern: #"(?:^|\s)#([A-Za-z0-9_-]+)"#) {
            let ns = text as NSString
            for m in tagRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
                tags.append(ns.substring(with: m.range(at: 1)))
            }
        }
        if let projRegex = try? NSRegularExpression(pattern: #"(?:^|\s)\+([A-Za-z0-9_-]+)"#) {
            let ns = text as NSString
            if let m = projRegex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) {
                project = ns.substring(with: m.range(at: 1))
            }
        }
        return (tags, project)
    }

    /// Removes matched date/location ranges from the raw title and cleans up whitespace/punctuation.
    static func cleanTitle(_ text: String, removing ranges: [Range<String.Index>]) -> String {
        var out = text
        // Sort descending by lowerBound and skip overlapping ranges.
        let sorted = ranges.sorted { $0.lowerBound > $1.lowerBound }
        var lastLower = out.endIndex
        for r in sorted {
            guard r.upperBound <= lastLower else { continue }
            out.removeSubrange(r)
            lastLower = r.lowerBound
        }
        // Strip #tags and +project tokens from the display title
        out = out.replacingOccurrences(of: #"(?:^|\s)[#+][A-Za-z0-9_-]+"#, with: "", options: .regularExpression)
        out = out.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ":-–—,"))
        let cleaned = out.trimmingCharacters(in: trimChars)
        return cleaned.isEmpty ? text.trimmingCharacters(in: .whitespacesAndNewlines) : cleaned
    }

    /// Deterministic ID for note-created to-dos so Mac and iPhone sync merges them if both race.
    static func todoID(messageID: String?, fallbackKey: String) -> String {
        let base = (messageID?.isEmpty == false ? messageID! : fallbackKey).lowercased()
        return "note|\(base)"
    }

    /// Marker embedded in calendar event notes to prevent duplicate event creation across devices.
    static func eventTag(messageID: String?, fallbackKey: String) -> String {
        let base = (messageID?.isEmpty == false ? messageID! : fallbackKey).lowercased()
        return "\(eventMarker)\(base)"
    }

    /// Strips basic HTML tags from a MailMessage.html string into clean plain text.
    static func plainText(fromHTML html: String) -> String {
        guard !html.isEmpty else { return "" }
        var s = html.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?i)</(p|div|li|tr|h[1-6])>"#, with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        s = MIME.decodeEntities(s)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
