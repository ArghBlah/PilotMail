import Foundation

/// Boolean search: AND, OR, NOT, parentheses and "quoted phrases".
/// Gmail operators like from:, to:, subject:, has:attachment, after:2026/01/01, label: pass straight through.
///
///   (invoice OR receipt) AND from:acme NOT newsletter
///   "quarterly report" subject:budget
///
/// The same expression is used to search Gmail (translated to Gmail's syntax)
/// and to filter your to-dos locally.
indirect enum SearchExpr {
    case word(String)
    case not(SearchExpr)
    case and([SearchExpr])
    case or([SearchExpr])

    static func parse(_ input: String) -> SearchExpr? {
        var p = Parser(tokens: tokenize(input))
        return p.parseOr()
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
