import Foundation

/// One line of an IMAP reply. Literals ({123} blocks, e.g. message bodies) are kept separately as raw data.
struct IMAPLine {
    var text: String
    var literals: [Data] = []
}

/// Speaks IMAP over one connection. Not thread-safe: `IMAPService` only uses it from its own queue.
final class IMAPSession {
    private let socket: MailSocket
    private var tagCounter = 0
    private(set) var capabilities: Set<String> = []
    var selected: String?

    init(settings: IMAPSettings, email: String, password: String) throws {
        socket = try MailSocket(host: settings.imapHost, port: settings.imapPort, tls: true)
        let greeting = try socket.readLine()
        guard greeting.hasPrefix("* OK") || greeting.hasPrefix("* PREAUTH") else { throw MailError.server(greeting) }

        // iCloud wants the part before the @ (or sometimes the full address).
        var names: [String] = []
        let user = settings.username.trimmingCharacters(in: .whitespacesAndNewlines)
        for base in [user, email] where !base.isEmpty {
            if let at = base.firstIndex(of: "@") { names.append(String(base[..<at])) }
            names.append(base)
        }
        // NSOrderedSet preserves order while removing duplicates; all elements are Strings.
        names = (NSOrderedSet(array: names).array as? [String]) ?? names
        // App-specific passwords are shown as abcd-efgh-ijkl-mnop; try it as typed, then without dashes.
        let typed = password.filter { !$0.isWhitespace }
        var passwords = [typed]
        if typed.contains("-") { passwords.append(typed.replacingOccurrences(of: "-", with: "")) }

        // A few tries at most, so the server doesn't lock the account for too many failures.
        var lastError: Error = MailError.auth("no username", tried: [])
        var ok = false
        var tries = 0
        attempts: for pw in passwords {
            for name in names {
                guard tries < 4 else { break attempts }
                tries += 1
                do { _ = try command("LOGIN \(IMAPSession.quote(name)) \(IMAPSession.quote(pw))"); ok = true; break attempts }
                catch { lastError = error }
            }
        }
        guard ok else {
            if case MailError.server(let m) = lastError { throw MailError.auth(m, tried: names) }
            throw lastError
        }
        if let caps = try? command("CAPABILITY") {
            for l in caps where l.text.uppercased().hasPrefix("* CAPABILITY") {
                capabilities = Set(l.text.uppercased().split(separator: " ").dropFirst(2).map(String.init))
            }
        }
    }

    func close() {
        _ = try? command("LOGOUT")
        socket.close()
    }

    var canMove: Bool { capabilities.contains("MOVE") }
    var hasUIDPlus: Bool { capabilities.contains("UIDPLUS") }
    var canIdle: Bool { capabilities.contains("IDLE") }

    /// (6.0) Waits for the server to say something changed in the selected folder (IMAP IDLE).
    /// Returns true when new mail arrived or messages left the folder, false when time ran out
    /// or `stop` said to finish. `stop` is asked every few seconds.
    func idle(for seconds: TimeInterval, stop: () -> Bool) throws -> Bool {
        tagCounter += 1
        let tag = "P\(tagCounter)"
        try socket.write("\(tag) IDLE\r\n")
        while true {
            let line = try socket.readLine()
            if line.hasPrefix("+") { break }
            if line.hasPrefix(tag) { throw MailError.server(line) }
        }
        // Quiet waiting: (8.4) look for news once a second (was five times), give up a read every 5 seconds to check
        // `stop`. New mail still shows within about a second, and the Mac wakes up a fifth as often, which saves battery.
        let oldTimeout = socket.timeout, oldPoll = socket.pollMicroseconds
        socket.timeout = 5
        socket.pollMicroseconds = 1_000_000
        let end = Date().addingTimeInterval(seconds)
        var changed = false
        do {
            while !changed && Date() < end && !stop() {
                do {
                    let u = try socket.readLine().uppercased()
                    if u.hasSuffix(" EXISTS") || u.hasSuffix(" EXPUNGE") { changed = true }
                } catch MailError.timeout { continue }
            }
        } catch {
            socket.timeout = oldTimeout; socket.pollMicroseconds = oldPoll
            throw error
        }
        socket.timeout = oldTimeout
        socket.pollMicroseconds = oldPoll
        try socket.write("DONE\r\n")
        _ = try collect(tag)
        return changed
    }

    /// Sends a command and collects the untagged lines until the server says OK. Throws on NO / BAD.
    @discardableResult
    func command(_ cmd: String) throws -> [IMAPLine] {
        tagCounter += 1
        let tag = "P\(tagCounter)"
        try socket.write("\(tag) \(cmd)\r\n")
        return try collect(tag)
    }

    /// APPEND sends the message as a literal, after the server says "go ahead".
    func append(mailbox: String, flags: String, message: Data) throws {
        tagCounter += 1
        let tag = "P\(tagCounter)"
        try socket.write("\(tag) APPEND \(IMAPSession.mailboxArg(mailbox)) (\(flags)) {\(message.count)}\r\n")
        while true {
            let line = try socket.readLine()
            if line.hasPrefix("+") { break }
            if line.hasPrefix(tag) { throw MailError.server(line) }
        }
        try socket.write(message)
        try socket.write("\r\n")
        _ = try collect(tag)
    }

    private func collect(_ tag: String) throws -> [IMAPLine] {
        var out: [IMAPLine] = []
        while true {
            let line = try readResponse()
            if line.text.hasPrefix(tag + " ") {
                let rest = line.text.dropFirst(tag.count + 1)
                if rest.uppercased().hasPrefix("OK") { return out }
                throw MailError.server(String(rest.dropFirst(rest.hasPrefix("NO") ? 3 : 4)))
            }
            out.append(line)
        }
    }

    /// One whole response, reading any literals it contains.
    private func readResponse() throws -> IMAPLine {
        var result = IMAPLine(text: "")
        while true {
            let line = try socket.readLine()
            result.text += line
            // A literal: the line ends in {123} and the next 123 bytes are data.
            if line.hasSuffix("}"), let open = line.lastIndex(of: "{"),
               let n = Int(line[line.index(after: open)..<line.index(before: line.endIndex)].replacingOccurrences(of: "+", with: "")) {
                result.literals.append(try socket.read(count: n))
                result.text += "\u{1}"   // marks where the literal was
                continue
            }
            return result
        }
    }

    // MARK: Helpers

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func mailboxArg(_ name: String) -> String { quote(MUTF7.encode(name)) }

    /// Selects a folder; returns how many messages it has.
    @discardableResult
    func select(_ mailbox: String) throws -> Int {
        let lines = try command("SELECT \(IMAPSession.mailboxArg(mailbox))")
        selected = mailbox
        for l in lines {
            let parts = l.text.split(separator: " ")
            if parts.count >= 3,
               parts[2].uppercased() == "EXISTS",
               let count = Int(parts[1]) {
                return count
            }
        }
        return 0
    }

    func uidSearch(_ criteria: String) throws -> [Int] {
        let lines = try command("UID SEARCH \(criteria)")
        return lines.filter { $0.text.uppercased().hasPrefix("* SEARCH") }
            .flatMap { $0.text.split(separator: " ").dropFirst(2).compactMap { Int($0) } }
    }

    /// Moves messages to another folder (MOVE if the server has it, otherwise copy + delete).
    func move(uids: [Int], to target: String) throws {
        guard !uids.isEmpty else { return }
        let set = uids.map(String.init).joined(separator: ",")
        if canMove {
            try command("UID MOVE \(set) \(IMAPSession.mailboxArg(target))")
        } else {
            try command("UID COPY \(set) \(IMAPSession.mailboxArg(target))")
            try command("UID STORE \(set) +FLAGS.SILENT (\\Deleted)")
            try command(hasUIDPlus ? "UID EXPUNGE \(set)" : "EXPUNGE")
        }
    }
}

// MARK: - Message headers from a FETCH

struct IMAPHeader {
    let mailbox: String
    let uid: Int
    let seen: Bool
    let flagged: Bool
    let date: Date
    let from: String
    let subject: String
    let messageID: String      // cleaned, used as the message's ID in the app
    let root: String           // the conversation it belongs to
    var listUnsubscribe = ""
    var oneClick = false
    /// (6.0) Every message this one says it follows (References + In-Reply-To), for grouping conversations.
    var refs: [String] = []
    var hasRefs: Bool { !refs.isEmpty }
    /// (9.3) To + Cc addresses, lowercased.
    var recipients: [String] = []

    static let headerFields = "BODY.PEEK[HEADER.FIELDS (FROM TO CC SUBJECT DATE MESSAGE-ID REFERENCES IN-REPLY-TO LIST-UNSUBSCRIBE LIST-UNSUBSCRIBE-POST)]"

    static func parse(_ line: IMAPLine, mailbox: String) -> IMAPHeader? {
        guard line.text.contains(" FETCH ("), let uid = number(after: "UID ", in: line.text) else { return nil }
        let flags = flagList(line.text)
        let part = line.literals.first.map { RawMIME.parse($0) } ?? RawMIME.Part()
        let mid = part.header("Message-ID") ?? ""
        let cleanMID = mid.isEmpty ? "uid-\(mailbox)-\(uid)" : RawMIME.cleanID(mid)
        let date = internalDate(line.text) ?? rfcDate(part.header("Date") ?? "") ?? Date(timeIntervalSince1970: 0)
        return IMAPHeader(
            mailbox: mailbox, uid: uid,
            seen: flags.contains("\\SEEN"), flagged: flags.contains("\\FLAGGED"),
            date: date,
            from: part.header("From") ?? "",
            subject: part.header("Subject") ?? "",
            messageID: cleanMID,
            root: mid.isEmpty ? cleanMID : RawMIME.threadRoot(messageID: mid, references: part.header("References") ?? "",
                                                              inReplyTo: part.header("In-Reply-To") ?? ""),
            listUnsubscribe: part.header("List-Unsubscribe") ?? "",
            oneClick: (part.header("List-Unsubscribe-Post") ?? "").lowercased().contains("one-click"),
            refs: RawMIME.ids(in: part.header("References") ?? "") + RawMIME.ids(in: part.header("In-Reply-To") ?? ""),
            recipients: MailDedupe.addresses(part.header("To"), part.header("Cc")))
    }

    static func number(after key: String, in text: String) -> Int? {
        guard let r = text.range(of: key) else { return nil }
        return Int(text[r.upperBound...].prefix { $0.isNumber })
    }

    static func flagList(_ text: String) -> Set<String> {
        // " FLAGS (" or "(FLAGS (", not the "HEADER.FIELDS (" part of the request echo.
        guard let r = text.range(of: " FLAGS (") ?? text.range(of: "(FLAGS ("), let end = text[r.upperBound...].firstIndex(of: ")") else { return [] }
        return Set(text[r.upperBound..<end].uppercased().split(separator: " ").map(String.init))
    }

    // Made once: creating a date formatter for every email header was a noticeable cost on big folders.
    private static let internalFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "d-MMM-yyyy HH:mm:ss Z"
        return f
    }()
    private static let rfcFormats: [DateFormatter] = ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z"].map { fmt in
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = fmt
        return f
    }

    static func internalDate(_ text: String) -> Date? {
        guard let r = text.range(of: "INTERNALDATE \""), let end = text[r.upperBound...].firstIndex(of: "\"") else { return nil }
        return internalFormat.date(from: text[r.upperBound..<end].trimmingCharacters(in: .whitespaces))
    }

    static func rfcDate(_ s: String) -> Date? {
        let cleaned = s.replacingOccurrences(of: "\\s*\\(.*\\)$", with: "", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        for f in rfcFormats {
            if let d = f.date(from: cleaned) { return d }
        }
        return nil
    }
}

// MARK: - Folder names

/// IMAP's "modified UTF-7" for folder names with accents or emoji (e.g. "Entwürfe" ↔ "Entw&APw-rfe").
enum MUTF7 {
    static func encode(_ s: String) -> String {
        var out = ""
        var pending: [UInt16] = []
        func flush() {
            guard !pending.isEmpty else { return }
            var bytes: [UInt8] = []
            for u in pending { bytes.append(UInt8(u >> 8)); bytes.append(UInt8(u & 0xFF)) }
            let b64 = Data(bytes).base64EncodedString().replacingOccurrences(of: "/", with: ",").replacingOccurrences(of: "=", with: "")
            out += "&\(b64)-"
            pending = []
        }
        for scalar in s.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value <= 0x7E {
                flush()
                out += scalar == "&" ? "&-" : String(scalar)
            } else {
                pending += Array(String(scalar).utf16)
            }
        }
        flush()
        return out
    }

    static func decode(_ s: String) -> String {
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            guard c == "&", let dash = s[i...].firstIndex(of: "-") else { out.append(c); i = s.index(after: i); continue }
            let inner = s[s.index(after: i)..<dash]
            if inner.isEmpty { out += "&" }
            else {
                var b64 = inner.replacingOccurrences(of: ",", with: "/")
                while b64.count % 4 != 0 { b64 += "=" }
                if let data = Data(base64Encoded: b64) {
                    let units = stride(from: 0, to: data.count - 1, by: 2).map { UInt16(data[$0]) << 8 | UInt16(data[$0 + 1]) }
                    out += String(decoding: units, as: UTF16.self)
                }
            }
            i = s.index(after: dash)
        }
        return out
    }
}
