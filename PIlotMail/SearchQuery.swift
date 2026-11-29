import Foundation

/// Boolean search: AND, OR, NOT, parentheses and "quoted phrases".
/// Gmail operators like from:, to:, subject:, has:attachment, after:2026/01/01, label: pass straight through.
///
///   (invoice OR receipt) AND from:acme NOT newsletter
///   "quarterly report" subject:budget
///
/// The same expression is used to search Gmail (translated to Gmail's syntax)
/// and to filter your to-dos locally.
indirect enum SearchExpr: Sendable {
    case word(String)
    case not(SearchExpr)
    case and([SearchExpr])
    case or([SearchExpr])

    static func parse(_ input: String) -> SearchExpr? {
        var p = Parser(tokens: tokenize(input))
        return p.parseOr()
    }

    /// (8.6) What's wrong with a search, in plain words, or nil if it's fine. Searching used to quietly skip
    /// the part it couldn't understand, so "bus) train" only looked for "bus".
    static func problem(in input: String) -> String? {
        if input.filter({ $0 == "\"" }).count % 2 == 1 { return "A quote mark (\") isn't closed." }
        let tokens = tokenize(input)
        var depth = 0
        for t in tokens {
            if t == .open { depth += 1 }
            if t == .close {
                depth -= 1
                if depth < 0 { return "There's a “)” without a “(” before it." }
            }
        }
        if depth > 0 { return "A “(” isn't closed with a “)”." }
        for (n, t) in tokens.enumerated() where t == .or || t == .and || t == .not {
            let next: Token? = n + 1 < tokens.count ? tokens[n + 1] : nil
            let prev: Token? = n > 0 ? tokens[n - 1] : nil
            let name = t == .or ? "OR" : t == .and ? "AND" : "NOT"
            if next == nil || next == .close || next == .or || next == .and { return "“\(name)” needs something after it." }
            if t != .not && (prev == nil || prev == .open || prev == .or || prev == .and || prev == .not) {
                return "“\(name)” needs something before it."
            }
        }
        return nil
    }

    /// Gmail's own syntax: AND is implied, OR stays, NOT becomes "-".
    var gmail: String {
        switch self {
        case .word(let w): return w
        case .not(let e):
            if case .word = e { return "-\(e.gmail)" }
            return "-(\(e.gmail))"
        case .and(let es): return es.map(\.gmailGrouped).joined(separator: " ")
        case .or(let es): return es.map(\.gmailGrouped).joined(separator: " OR ")
        }
    }
    private var gmailGrouped: String {
        switch self {
        case .and(let es) where es.count > 1: return "(\(gmail))"
        case .or(let es) where es.count > 1: return "(\(gmail))"
        default: return gmail
        }
    }

    /// IMAP's search syntax (for iCloud and other IMAP accounts). Covers the common Gmail-style filters.
    var imap: String {
        switch self {
        case .word(let w): return SearchExpr.imapKey(w)
        case .not(let e): return "NOT \(e.imapGrouped)"
        case .and(let es): return es.map(\.imapGrouped).joined(separator: " ")
        case .or(let es):
            // IMAP's OR takes exactly two: OR a (OR b c)
            guard var out = es.last?.imapGrouped else { return "ALL" }
            for e in es.dropLast().reversed() { out = "OR \(e.imapGrouped) \(out)" }
            return out
        }
    }
    private var imapGrouped: String {
        if case .and(let es) = self, es.count > 1 { return "(\(imap))" }
        return imap
    }

    private static func imapKey(_ word: String) -> String {
        func q(_ s: String) -> String {
            let t = s.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return "\"" + t.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        guard !word.hasPrefix("\""), let colon = word.firstIndex(of: ":") else { return "TEXT \(q(word))" }
        let field = word[..<colon].lowercased()
        let value = String(word[word.index(after: colon)...])
        func date(_ v: String) -> String {
            let parts = v.split(whereSeparator: { $0 == "/" || $0 == "-" }).compactMap { Int($0) }
            guard parts.count == 3 else { return q(v) }
            let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
            return "\(parts[2])-\(months[max(0, min(11, parts[1] - 1))])-\(parts[0])"
        }
        switch field {
        case "from": return "FROM \(q(value))"
        case "to": return "TO \(q(value))"
        case "cc": return "CC \(q(value))"
        case "bcc": return "BCC \(q(value))"
        case "subject": return "SUBJECT \(q(value))"
        case "after", "since", "newer": return "SINCE \(date(value))"
        case "before", "older": return "BEFORE \(date(value))"
        case "larger", "smaller":
            let v = value.uppercased()
            let mult = v.hasSuffix("M") ? 1_000_000 : v.hasSuffix("K") ? 1_000 : 1
            let n = (Int(v.trimmingCharacters(in: CharacterSet(charactersIn: "MK"))) ?? 0) * mult
            return "\(field == "larger" ? "LARGER" : "SMALLER") \(n)"
        case "is":
            switch value.lowercased() {
            case "unread": return "UNSEEN"
            case "read": return "SEEN"
            case "starred", "flagged": return "FLAGGED"
            default: return "ALL"
            }
        case "has":
            return value.lowercased().hasPrefix("attachment") ? "HEADER Content-Type \"multipart/mixed\"" : "ALL"
        default: return "TEXT \(q(value))"
        }
    }

    /// Local matching against any text (case-insensitive). "field:value" words match on the value.
    func matches(_ text: String) -> Bool {
        switch self {
        case .word(var w):
            if let colon = w.firstIndex(of: ":"), !w.hasPrefix("\"") { w = String(w[w.index(after: colon)...]) }
            w = w.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return w.isEmpty || text.localizedCaseInsensitiveContains(w)
        case .not(let e): return !e.matches(text)
        case .and(let es): return es.allSatisfy { $0.matches(text) }
        case .or(let es): return es.contains { $0.matches(text) }
        }
    }

    // MARK: - Tokenizer & parser

    private enum Token: Equatable { case word(String), and, or, not, open, close }

    private static func tokenize(_ s: String) -> [Token] {
        var tokens: [Token] = []
        var current = ""
        var inQuote = false
        func flush() {
            guard !current.isEmpty else { return }
            switch current {
            case "AND", "&&": tokens.append(.and)
            case "OR", "||": tokens.append(.or)
            case "NOT": tokens.append(.not)
            default:
                if current.hasPrefix("-") && current.count > 1 {
                    tokens.append(.not); tokens.append(.word(String(current.dropFirst())))
                } else { tokens.append(.word(current)) }
            }
            current = ""
        }
        for ch in s {
            if ch == "\"" { inQuote.toggle(); current.append(ch); continue }
            if inQuote { current.append(ch); continue }
            switch ch {
            case "(": flush(); tokens.append(.open)
            case ")": flush(); tokens.append(.close)
            case " ", "\t", "\n": flush()
            default: current.append(ch)
            }
        }
        flush()
        return tokens
    }

    private struct Parser {
        var tokens: [Token]
        var i = 0
        var peek: Token? { i < tokens.count ? tokens[i] : nil }

        mutating func parseOr() -> SearchExpr? {
            var parts: [SearchExpr] = []
            if let first = parseAnd() { parts.append(first) }
            while peek == .or {
                i += 1
                if let next = parseAnd() { parts.append(next) }
            }
            if parts.isEmpty { return nil }
            return parts.count == 1 ? parts[0] : .or(parts)
        }

        mutating func parseAnd() -> SearchExpr? {
            var parts: [SearchExpr] = []
            while let t = peek, t != .or, t != .close {
                if t == .and { i += 1; continue }
                if let f = parseFactor() { parts.append(f) } else { break }
            }
            if parts.isEmpty { return nil }
            return parts.count == 1 ? parts[0] : .and(parts)
        }

        mutating func parseFactor() -> SearchExpr? {
            guard let t = peek else { return nil }
            switch t {
            case .not:
                i += 1
                return parseFactor().map { .not($0) }
            case .open:
                i += 1
                let e = parseOr()
                if peek == .close { i += 1 }
                return e
            case .word(let w):
                i += 1
                return .word(w)
            default:
                i += 1
                return nil
            }
        }
    }
}

extension SearchExpr {
    /// The words and phrases to highlight in matching emails: everything you searched for,
    /// except NOT parts and filters like from:, after: or has: (subject:/body: values do count).
    var highlightTerms: [String] {
        switch self {
        case .word(let w):
            var t = w
            if !t.hasPrefix("\""), let colon = t.firstIndex(of: ":") {
                let field = t[..<colon].lowercased()
                guard ["subject", "body", "text"].contains(field) else { return [] }
                t = String(t[t.index(after: colon)...])
            }
            t = t.trimmingCharacters(in: CharacterSet(charactersIn: "\"()"))
            let upper = t.uppercased()
            guard t.count >= 2, upper != "AND", upper != "OR", upper != "NOT" else { return [] }
            return [t]
        case .not: return []
        case .and(let es), .or(let es):
            var seen = Set<String>()
            return es.flatMap(\.highlightTerms).filter { seen.insert($0.lowercased()).inserted }
        }
    }
}
