import Foundation
import SwiftUI

/// Shared data structures for delayed/scheduled sending and snoozing (both Mac and iOS).

/// An email signature you write in Settings → Compose.
public struct Signature: Codable, Identifiable, Hashable, Sendable {
    public var id = UUID().uuidString
    public var name: String
    public var text: String

    public init(id: String = UUID().uuidString, name: String, text: String) {
        self.id = id
        self.name = name
        self.text = text
    }
}

/// A conversation snoozed until a specific time.
/// Kept on disk so it survives quitting and syncs via the existing sync mechanism.
public struct SnoozedMail: Codable, Identifiable, Sendable {
    public var id: String                    // conversation ID (account|threadID or just threadID)
    public let account: String
    public let threadID: String?
    public let subject: String
    public let from: String
    public let fromAddress: String
    public let snippet: String
    public var unsnoozeAt: Date
    public var lastError: String?
    public let messageCount: Int
    public let date: Date                   // original message date

    public init(
        id: String,
        account: String,
        threadID: String?,
        subject: String,
        from: String,
        fromAddress: String,
        snippet: String,
        unsnoozeAt: Date,
        messageCount: Int,
        date: Date
    ) {
        self.id = id
        self.account = account
        self.threadID = threadID
        self.subject = subject
        self.from = from
        self.fromAddress = fromAddress
        self.snippet = snippet
        self.unsnoozeAt = unsnoozeAt
        self.messageCount = messageCount
        self.date = date
    }
}

/// Quick snooze time options.
public enum SnoozeOption: String, CaseIterable, Identifiable, Sendable {
    case laterToday = "laterToday"
    case tomorrowMorning = "tomorrowMorning"
    case tomorrowEvening = "tomorrowEvening"
    case thisWeekend = "thisWeekend"
    case nextWeek = "nextWeek"
    case pickDate = "pickDate"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .laterToday: return "Later today"
        case .tomorrowMorning: return "Tomorrow morning"
        case .tomorrowEvening: return "Tomorrow evening"
        case .thisWeekend: return "This weekend"
        case .nextWeek: return "Next week"
        case .pickDate: return "Pick date & time…"
        }
    }

    /// Returns the date for this option, or nil for "Pick date & time".
    public func date(from now: Date = Date()) -> Date? {
        let cal = Calendar.current
        switch self {
        case .laterToday:
            // 6 PM today, or tomorrow 6 PM if it's already past 6 PM
            let today6pm = cal.date(bySettingHour: 18, minute: 0, second: 0, of: now) ?? now
            return today6pm > now ? today6pm : cal.date(byAdding: .day, value: 1, to: today6pm)
        case .tomorrowMorning:
            let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now))!
            return cal.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow)
        case .tomorrowEvening:
            let tomorrow = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now))!
            return cal.date(bySettingHour: 18, minute: 0, second: 0, of: tomorrow)
        case .thisWeekend:
            let weekday = cal.component(.weekday, from: now)
            // Sunday = 1, Saturday = 7
            let daysUntilSaturday = (7 - weekday + 7) % 7
            let saturday = cal.date(byAdding: .day, value: daysUntilSaturday == 0 ? 7 : daysUntilSaturday, to: cal.startOfDay(for: now))!
            return cal.date(bySettingHour: 9, minute: 0, second: 0, of: saturday)
        case .nextWeek:
            let monday = cal.date(byAdding: .day, value: (8 - cal.component(.weekday, from: now)) % 7 + 1, to: cal.startOfDay(for: now))!
            return cal.date(bySettingHour: 9, minute: 0, second: 0, of: monday)
        case .pickDate:
            return nil
        }
    }
}

/// A message waiting to be sent (delayed send / Send Later). Kept on disk so it survives quitting.
/// The `draft` field is platform-specific (ComposeDraft on Mac, PhoneDraft on iOS).
public struct ScheduledSend<Draft: Codable & Sendable>: Codable, Identifiable, Sendable {
    public var id = UUID().uuidString
    public let account: String
    public let raw: String              // the finished email, ready for Gmail
    public let threadID: String?
    public var sendAt: Date
    public let subject: String
    public let to: String
    public let draft: Draft             // so "Undo" can reopen it for editing
    public let attachments: [MIME.OutgoingAttachment]
    public var lastError: String?
    public var archiveThread: String? = nil   // "account|threadID" to archive once it has gone
    public var retryCount: Int = 0          // number of retry attempts
    public var permanentFailure: Bool = false  // true if error is permanent (stop retrying)

    public init(
        id: String = UUID().uuidString,
        account: String,
        raw: String,
        threadID: String?,
        sendAt: Date,
        subject: String,
        to: String,
        draft: Draft,
        attachments: [MIME.OutgoingAttachment],
        lastError: String? = nil,
        archiveThread: String? = nil
    ) {
        self.id = id
        self.account = account
        self.raw = raw
        self.threadID = threadID
        self.sendAt = sendAt
        self.subject = subject
        self.to = to
        self.draft = draft
        self.attachments = attachments
        self.lastError = lastError
        self.archiveThread = archiveThread
    }
}

/// Delay choices for Settings → Compose.
public enum SendDelay: Int, CaseIterable, Identifiable, Sendable {
    case off = 0, s10 = 10, s30 = 30, m1 = 60, m2 = 120, m5 = 300

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .off: return "Off (send right away)"
        case .s10: return "10 seconds"
        case .s30: return "30 seconds"
        case .m1: return "1 minute"
        case .m2: return "2 minutes"
        case .m5: return "5 minutes"
        }
    }
}

/// Type-erased wrapper for when we need to store ScheduledSend without knowing the Draft type at compile time.
public struct AnyScheduledSend: Codable, Identifiable, Sendable {
    public var id: String
    public let account: String
    public let raw: String
    public let threadID: String?
    public var sendAt: Date
    public let subject: String
    public let to: String
    public let draftData: Data        // JSON-encoded draft (ComposeDraft or PhoneDraft)
    public let attachments: [MIME.OutgoingAttachment]
    public var lastError: String?
    public var archiveThread: String?
    public var retryCount: Int = 0
    public var permanentFailure: Bool = false

    public init<Draft: Codable & Sendable>(_ item: ScheduledSend<Draft>) throws {
        self.id = item.id
        self.account = item.account
        self.raw = item.raw
        self.threadID = item.threadID
        self.sendAt = item.sendAt
        self.subject = item.subject
        self.to = item.to
        self.draftData = try JSONEncoder().encode(item.draft)
        self.attachments = item.attachments
        self.lastError = item.lastError
        self.archiveThread = item.archiveThread
        self.retryCount = item.retryCount
        self.permanentFailure = item.permanentFailure
    }

    public func decodeDraft<Draft: Codable & Sendable>(as type: Draft.Type) throws -> Draft {
        try JSONDecoder().decode(Draft.self, from: draftData)
    }
}

/// A PGP key (public or private) stored in Pilot Mail.
public struct PGPKey: Codable, Identifiable, Hashable, Sendable {
    public var id: String { fingerprint }
    public let fingerprint: String
    public let keyID: String              // short key ID (last 8 or 16 chars of fingerprint)
    public let userIDs: [String]          // "Name <email>" from the key
    public let isPrivate: Bool
    public let algorithm: String          // "RSA", "ECC", "Ed25519", etc.
    public let keySize: Int               // bits
    public let created: Date
    public let expires: Date?             // nil = never expires
    public let canSign: Bool
    public let canEncrypt: Bool
    public let canCertify: Bool
    public let trust: TrustLevel          // user-assigned trust for this key
    public let isRevoked: Bool
    public let keyData: Data              // armored public key (for private keys, this is just the public portion)

    public init(
        fingerprint: String,
        keyID: String,
        userIDs: [String],
        isPrivate: Bool,
        algorithm: String,
        keySize: Int,
        created: Date,
        expires: Date?,
        canSign: Bool,
        canEncrypt: Bool,
        canCertify: Bool,
        trust: TrustLevel = .undefined,
        isRevoked: Bool = false,
        keyData: Data
    ) {
        self.fingerprint = fingerprint
        self.keyID = keyID
        self.userIDs = userIDs
        self.isPrivate = isPrivate
        self.algorithm = algorithm
        self.keySize = keySize
        self.created = created
        self.expires = expires
        self.canSign = canSign
        self.canEncrypt = canEncrypt
        self.canCertify = canCertify
        self.trust = trust
        self.isRevoked = isRevoked
        self.keyData = keyData
    }

    /// The primary email address from userIDs, if any.
    public var primaryEmail: String? {
        userIDs.compactMap { MIME.address($0).lowercased() }.first
    }

    /// A short display name: "Name <email> (keyID)"
    public var displayName: String {
        let name = userIDs.first ?? "Unknown"
        return "\(name) (\(keyID))"
    }
}

/// Trust level for a PGP key (OpenPGP trust model).
public enum TrustLevel: Int, Codable, CaseIterable, Identifiable, Sendable {
    case undefined = 0      // q - unknown
    case never = 1          // n - never trust
    case marginal = 2       // m - marginally trusted
    case full = 3           // f - fully trusted
    case ultimate = 4       // u - ultimately trusted (your own keys)

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .undefined: return "Undefined"
        case .never: return "Never"
        case .marginal: return "Marginal"
        case .full: return "Full"
        case .ultimate: return "Ultimate"
        }
    }

    public var shortLabel: String {
        switch self {
        case .undefined: return "?"
        case .never: return "Never"
        case .marginal: return "Marginal"
        case .full: return "Full"
        case .ultimate: return "Ultimate"
        }
    }
}

/// Result of a PGP operation (sign, encrypt, verify, decrypt).
public struct PGPResult: Sendable {
    public let success: Bool
    public let data: Data?              // output data (signed, encrypted, or decrypted)
    public let armored: String?         // ASCII-armored output
    public let error: String?
    public let signatures: [PGPSignatureInfo]?  // for verify operations
    public let encryptionInfo: PGPEncryptionInfo? // for decrypt operations

    public static func success(data: Data, armored: String? = nil, signatures: [PGPSignatureInfo]? = nil, encryptionInfo: PGPEncryptionInfo? = nil) -> PGPResult {
        PGPResult(success: true, data: data, armored: armored, error: nil, signatures: signatures, encryptionInfo: encryptionInfo)
    }

    public static func failure(_ error: String) -> PGPResult {
        PGPResult(success: false, data: nil, armored: nil, error: error, signatures: nil, encryptionInfo: nil)
    }
}

/// Information about a verified signature.
public struct PGPSignatureInfo: Codable, Sendable {
    public let keyID: String
    public let fingerprint: String
    public let userID: String?
    public let created: Date
    public let expires: Date?
    public let valid: Bool
    public let error: String?

    public init(keyID: String, fingerprint: String, userID: String?, created: Date, expires: Date?, valid: Bool, error: String? = nil) {
        self.keyID = keyID
        self.fingerprint = fingerprint
        self.userID = userID
        self.created = created
        self.expires = expires
        self.valid = valid
        self.error = error
    }
}

/// Information about decryption.
public struct PGPEncryptionInfo: Codable, Sendable {
    public let keyID: String            // key used for encryption
    public let algorithm: String        // symmetric cipher used
    public let sessionKeyDecrypted: Bool

    public init(keyID: String, algorithm: String, sessionKeyDecrypted: Bool) {
        self.keyID = keyID
        self.algorithm = algorithm
        self.sessionKeyDecrypted = sessionKeyDecrypted
    }
}

/// PGP operations requested when composing.
public struct PGPOptions: Codable, Sendable {
    public var sign: Bool = false
    public var encrypt: Bool = false
    public var signKeyFingerprint: String?    // which private key to sign with
    public var encryptKeyFingerprints: [String] = []  // recipient public keys
    public var armor: Bool = true             // ASCII armor output

    public init() {}
}

/// MIME build options extended with PGP.
public struct MIMEPGPOptions: Sendable {
    public var pgp: PGPOptions = PGPOptions()
    public var signKey: PGPKey?               // resolved private key for signing
    public var encryptKeys: [PGPKey] = []     // resolved public keys for encryption

    public init() {}
}

/// Shared Markdown to HTML rendering (platform-independent).
public enum MarkdownRenderer {
    /// Converts Markdown to HTML for email sending.
    /// Uses a built-in simple parser (add swift-markdown package for full CommonMark support).
    public static func html(from markdown: String) -> String {
        return simpleMarkdownToHTML(markdown)
    }

    /// Simple Markdown to HTML conversion (no external dependency).
    private static func simpleMarkdownToHTML(_ markdown: String) -> String {
        var html = markdown

        // Escape HTML first
        html = html.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")

        // Extract fenced code blocks first so inline code / emphasis don't corrupt them.
        var codeBlocks: [String] = []
        if let fencedRegex = try? NSRegularExpression(pattern: #"(?s)```[^\n]*\n?(.*?)```"#) {
            let ns = html as NSString
            let matches = fencedRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let code = ns.substring(with: m.range(at: 1))
                let token = "\u{E000}CODEBLOCK\(codeBlocks.count)\u{E001}"
                codeBlocks.append("<pre><code>\(code)</code></pre>")
                if let range = Range(m.range, in: html) {
                    html.replaceSubrange(range, with: token)
                }
            }
        }

        // Inline code (also protected from emphasis/link passes)
        var inlineCodes: [String] = []
        if let inlineRegex = try? NSRegularExpression(pattern: #"`([^`\n]+)`"#) {
            let ns = html as NSString
            let matches = inlineRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let code = ns.substring(with: m.range(at: 1))
                let token = "\u{E000}INLINECODE\(inlineCodes.count)\u{E001}"
                inlineCodes.append("<code>\(code)</code>")
                if let range = Range(m.range, in: html) {
                    html.replaceSubrange(range, with: token)
                }
            }
        }

        // Links (only safe schemes: http, https, mailto; protect href from underscore emphasis)
        var linkHolders: [String] = []
        if let linkRegex = try? NSRegularExpression(pattern: #"\[([^\]]+)\]\(([^)\s]+)\)"#) {
            let ns = html as NSString
            let matches = linkRegex.matches(in: html, range: NSRange(location: 0, length: ns.length))
            for m in matches.reversed() {
                let label = ns.substring(with: m.range(at: 1))
                let rawURL = ns.substring(with: m.range(at: 2))
                let lower = rawURL.lowercased()
                guard lower.hasPrefix("https://") || lower.hasPrefix("http://") || lower.hasPrefix("mailto:") else { continue }
                let safeURL = rawURL.replacingOccurrences(of: "\"", with: "&quot;")
                let token = "\u{E000}LINK\(linkHolders.count)\u{E001}"
                linkHolders.append("<a href=\"\(safeURL)\">\(label)</a>")
                if let range = Range(m.range, in: html) {
                    html.replaceSubrange(range, with: token)
                }
            }
        }

        // Headers
        html = html.replacingOccurrences(of: #"(?m)^### (.+)$"#, with: "<h3>$1</h3>", options: .regularExpression)
        html = html.replacingOccurrences(of: #"(?m)^## (.+)$"#, with: "<h2>$1</h2>", options: .regularExpression)
        html = html.replacingOccurrences(of: #"(?m)^# (.+)$"#, with: "<h1>$1</h1>", options: .regularExpression)

        // Bold and italic (require word boundaries for underscore italics so snake_case isn't mangled)
        html = html.replacingOccurrences(of: #"\*\*(.+?)\*\*"#, with: "<strong>$1</strong>", options: .regularExpression)
        html = html.replacingOccurrences(of: #"(?<![A-Za-z0-9])__(.+?)__(?![A-Za-z0-9])"#, with: "<strong>$1</strong>", options: .regularExpression)
        html = html.replacingOccurrences(of: #"\*(.+?)\*"#, with: "<em>$1</em>", options: .regularExpression)
        html = html.replacingOccurrences(of: #"(?<![A-Za-z0-9])_([^_\n]+)_(?![A-Za-z0-9])"#, with: "<em>$1</em>", options: .regularExpression)

        // Blockquotes (matching escaped "&gt; ")
        html = html.replacingOccurrences(of: #"(?m)^&gt; (.+)$"#, with: "<blockquote>$1</blockquote>", options: .regularExpression)

        // Horizontal rule
        html = html.replacingOccurrences(of: #"(?m)^---$"#, with: "<hr>", options: .regularExpression)
        html = html.replacingOccurrences(of: #"(?m)^\*\*\*$"#, with: "<hr>", options: .regularExpression)

        // Lists (simple handling)
        let lines = html.components(separatedBy: "\n")
        var result: [String] = []
        var inUnorderedList = false
        var inOrderedList = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
                if !inUnorderedList {
                    result.append("<ul>")
                    inUnorderedList = true
                }
                if inOrderedList {
                    result.append("</ol>")
                    inOrderedList = false
                }
                let content = String(trimmed.dropFirst(2))
                result.append("<li>\(content)</li>")
            } else if let match = trimmed.range(of: #"^\d+\. "#, options: .regularExpression) {
                if !inOrderedList {
                    result.append("<ol>")
                    inOrderedList = true
                }
                if inUnorderedList {
                    result.append("</ul>")
                    inUnorderedList = false
                }
                let content = String(trimmed[match.upperBound...])
                result.append("<li>\(content)</li>")
            } else {
                if inUnorderedList {
                    result.append("</ul>")
                    inUnorderedList = false
                }
                if inOrderedList {
                    result.append("</ol>")
                    inOrderedList = false
                }
                if !trimmed.isEmpty {
                    let isBlock = trimmed.hasPrefix("<h") || trimmed.hasPrefix("<blockquote") || trimmed == "<hr>" || trimmed.hasPrefix("\u{E000}CODEBLOCK")
                    result.append(isBlock ? line : "<p>\(line)</p>")
                } else {
                    result.append("<br>")
                }
            }
        }

        if inUnorderedList { result.append("</ul>") }
        if inOrderedList { result.append("</ol>") }

        html = result.joined(separator: "\n")

        // Restore protected tokens
        for (i, link) in linkHolders.enumerated() {
            html = html.replacingOccurrences(of: "\u{E000}LINK\(i)\u{E001}", with: link)
        }
        for (i, code) in inlineCodes.enumerated() {
            html = html.replacingOccurrences(of: "\u{E000}INLINECODE\(i)\u{E001}", with: code)
        }
        for (i, block) in codeBlocks.enumerated() {
            html = html.replacingOccurrences(of: "\u{E000}CODEBLOCK\(i)\u{E001}", with: block)
        }

        return "<div style=\"font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:14px;line-height:1.4\">\(html)</div>"
    }
}

// MARK: - Email Templates (shared)

/// A reusable email template or snippet.
public struct MailTemplate: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var name: String
    public var subject: String
    public var body: String

    public init(id: String = UUID().uuidString, name: String, subject: String = "", body: String) {
        self.id = id
        self.name = name
        self.subject = subject
        self.body = body
    }
}

/// Shared template placeholders.
public enum TemplatePlaceholder: String, CaseIterable, Sendable {
    case firstName = "{first name}"
    case name = "{name}"
    case myName = "{my name}"
    case date = "{date}"
    case day = "{day}"
    case tomorrow = "{tomorrow}"

    public var meaning: String {
        switch self {
        case .firstName: return "First name of the person you're writing to"
        case .name: return "Their full name"
        case .myName: return "Your name, from Settings"
        case .date: return "Today's date"
        case .day: return "Today's weekday"
        case .tomorrow: return "Tomorrow's date"
        }
    }
}

/// Shared template filling logic (platform-independent).
public struct TemplateRenderer {
    /// Fills in template placeholders.
    /// - Parameters:
    ///   - text: The template text with placeholders
    ///   - to: The To field (for {first name})
    ///   - myName: Your name from settings (for {my name})
    public static func fill(_ text: String, to: String, myName: String) -> String {
        let recipient = recipientName(from: to)
        let first = firstName(from: recipient)
        let cal = Calendar.current
        let tomorrow = cal.date(byAdding: .day, value: 1, to: Date()) ?? Date()

        let values: [(String, String)] = [
            (TemplatePlaceholder.firstName.rawValue, first),
            ("{firstname}", first), ("{first_name}", first),
            (TemplatePlaceholder.name.rawValue, recipient.isEmpty ? first : recipient),
            (TemplatePlaceholder.myName.rawValue, myName), ("{myname}", myName),
            (TemplatePlaceholder.date.rawValue, Date().formatted(.dateTime.day().month(.wide).year())),
            (TemplatePlaceholder.day.rawValue, Date().formatted(.dateTime.weekday(.wide))),
            (TemplatePlaceholder.tomorrow.rawValue, tomorrow.formatted(.dateTime.weekday(.wide).day().month(.wide)))
        ]

        var out = text
        for (token, value) in values {
            out = out.replacingOccurrences(of: token, with: value, options: .caseInsensitive)
        }
        return out
    }

    /// Extracts the recipient name from the To field (quote- and angle-bracket-aware).
    private static func recipientName(from to: String) -> String {
        let parts = MIME.splitAddressList(to).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard let first = parts.first else { return "" }

        // If it has "Name <email>" format, extract the name before "<"
        if let angleStart = first.lastIndex(of: "<") {
            let name = first[..<angleStart]
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'")))
            if !name.isEmpty && !name.contains("@") { return name }
        }

        // Otherwise try to extract from email local part
        let email = MIME.address(first)
        if let at = email.firstIndex(of: "@") {
            let local = String(email[..<at]).lowercased()
            let shared: Set<String> = ["info", "hello", "hi", "support", "help", "team", "contact", "admin", "sales", "billing",
                                       "office", "mail", "noreply", "no-reply", "accounts", "service", "enquiries", "inquiries"]
            let words = local.split(whereSeparator: { ".-_".contains($0) }).map(String.init)
            guard let f = words.first, !shared.contains(f), words.count <= 3,
                  words.allSatisfy({ $0.count >= 2 && $0.allSatisfy(\.isLetter) }) else { return "" }
            return words.map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
        return ""
    }

    /// Extracts first name from full name.
    private static func firstName(from full: String) -> String {
        guard let w = full.split(separator: " ").first else { return "there" }
        let word = String(w)
        if word == word.lowercased() || word == word.uppercased() {
            return word.prefix(1).uppercased() + word.dropFirst().lowercased()
        }
        return word
    }

    /// Replaces first name occurrences with {first name} placeholder when saving as template.
    public static func extractFirstNamePlaceholder(_ text: String, to: String) -> String {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = firstName(from: recipientName(from: to))
        if first != "there", first.count > 1 {
            // Use regex to replace whole word occurrences
            let pattern = "\\b" + NSRegularExpression.escapedPattern(for: first) + "\\b"
            if let regex = try? NSRegularExpression(pattern: pattern) {
                body = regex.stringByReplacingMatches(
                    in: body,
                    range: NSRange(location: 0, length: body.utf16.count),
                    withTemplate: TemplatePlaceholder.firstName.rawValue
                )
            }
        }
        return body
    }
}

// MARK: - Shared Templates Store

/// Shared storage for email templates (works on both Mac and iOS).
@MainActor
@Observable
public final class TemplatesStore: Sendable {
    public static let shared = TemplatesStore()

    public static let key = "mailTemplates"
    public static let myNameKey = "templatesMyName"

    public private(set) var all: [MailTemplate] = TemplatesStore.load() {
        didSet {
            if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: TemplatesStore.key) }
        }
    }

    private static func load() -> [MailTemplate] {
        if let data = UserDefaults.standard.data(forKey: key),
           let list = try? JSONDecoder().decode([MailTemplate].self, from: data) { return list }
        // Two to start you off. Change or delete them in Settings → Writing → Templates.
        return [
            MailTemplate(name: "Thanks, I'll get back to you",
                         body: "Hi {first name},\n\nThanks for this. I'll get back to you by the end of the week.\n\nBest,\n{my name}"),
            MailTemplate(name: "Sorry for the slow reply",
                         body: "Hi {first name},\n\nSorry for the slow reply! ")
        ]
    }

    /// Fills in the placeholders using the shared TemplateRenderer.
    /// - Parameters:
    ///   - text: The template text with placeholders
    ///   - to: The To field (for {first name})
    public func fill(_ text: String, to: String) -> String {
        let myName = UserDefaults.standard.string(forKey: TemplatesStore.myNameKey) ?? ""
        return TemplateRenderer.fill(text, to: to, myName: myName)
    }

    /// Extract first name placeholder when saving current message as template.
    public func extractFirstNamePlaceholder(_ text: String, to: String) -> String {
        TemplateRenderer.extractFirstNamePlaceholder(text, to: to)
    }

    /// Add a new template.
    public func add(_ template: MailTemplate) {
        all.append(template)
    }

    /// Remove a template by ID.
    public func remove(id: String) {
        all.removeAll { $0.id == id }
    }

    /// Move templates (for reordering).
    public func move(fromOffsets: IndexSet, toOffset: Int) {
        all.move(fromOffsets: fromOffsets, toOffset: toOffset)
    }
}