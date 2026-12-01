import Foundation

enum MailError: LocalizedError {
    case connect(String), timeout(String), closed, auth(String, tried: [String]), server(String), notFound
    var errorDescription: String? {
        switch self {
        case .connect(let h): return "Couldn't connect to \(h)."
        case .timeout(let h): return "\(h) took too long to answer."
        case .closed: return "The mail server closed the connection."
        case .auth(let m, let tried):
            let names = tried.isEmpty ? "" : " Usernames tried: \(tried.joined(separator: ", "))."
            return "Sign-in was refused (\(m)).\(names) For iCloud: the address must be your iCloud Mail address (@icloud.com, @me.com or @mac.com), not an Apple Account email from another provider, and the password must be an app-specific one."
        case .server(let m): return "The mail server said: \(m)"
        case .notFound: return "That message couldn't be found on the server (it may have been moved or deleted)."
        }
    }
}

/// A plain TCP connection with TLS, read line by line. Used only from one background queue at a time.
/// It blocks while waiting, which is fine because it never runs on the main thread.
final class MailSocket {
    let host: String
    private let input: InputStream
    private let output: OutputStream
    private var buffer: [UInt8] = []
    private var head = 0                 // where unread bytes start in `buffer`
    var timeout: TimeInterval = 45
    /// (6.0) How long to rest between looks for new bytes. Short while downloading; longer while waiting for news (IDLE).
    var pollMicroseconds: UInt32 = 3_000

    /// - Parameter tls: true = encrypted from the start (IMAP 993, SMTP 465). false = plain until `startTLS()` (SMTP 587).
    init(host: String, port: Int, tls: Bool) throws {
        self.host = host
        var i: InputStream?, o: OutputStream?
        Stream.getStreamsToHost(withName: host, port: port, inputStream: &i, outputStream: &o)
        guard let i, let o else { throw MailError.connect(host) }
        input = i; output = o
        if tls { applyTLS() }
        input.open(); output.open()
        try waitUntilOpen()
    }

    deinit { close() }

    func close() {
        input.close(); output.close()
    }

    /// Switches an open connection to TLS (after the server agrees to STARTTLS).
    func startTLS() throws {
        buffer.removeAll(); head = 0
        applyTLS()
    }

    private func applyTLS() {
        let settings: [String: Any] = [kCFStreamSSLPeerName as String: host]
        for s in [input, output] as [Stream] {
            _ = s.setProperty(StreamSocketSecurityLevel.negotiatedSSL.rawValue, forKey: .socketSecurityLevelKey)
            _ = s.setProperty(settings, forKey: Stream.PropertyKey(rawValue: kCFStreamPropertySSLSettings as String))
        }
    }

    private func waitUntilOpen() throws {
        let deadline = Date().addingTimeInterval(timeout)
        while input.streamStatus == .opening || output.streamStatus == .opening || input.streamStatus == .notOpen {
            if Date() > deadline { throw MailError.timeout(host) }
            usleep(10_000)
        }
        if let e = input.streamError ?? output.streamError { throw e }
    }

    // MARK: Writing

    func write(_ text: String) throws { try write(Data(text.utf8)) }

    func write(_ data: Data) throws {
        let bytes = [UInt8](data)
        var sent = 0
        let deadline = Date().addingTimeInterval(timeout + Double(bytes.count) / 50_000)
        while sent < bytes.count {
            if let e = output.streamError { throw e }
            if output.streamStatus == .closed || output.streamStatus == .atEnd { throw MailError.closed }
            if !output.hasSpaceAvailable {
                if Date() > deadline { throw MailError.timeout(host) }
                usleep(2_000)
                continue
            }
            let n = bytes[sent...].withUnsafeBufferPointer { output.write($0.baseAddress!, maxLength: min($0.count, 65_536)) }
            if n < 0 { throw output.streamError ?? MailError.closed }
            sent += n
        }
    }

    // MARK: Reading

    /// Waits for more bytes from the server.
    private func fill() throws {
        let deadline = Date().addingTimeInterval(timeout)
        var chunk = [UInt8](repeating: 0, count: 65_536)
        while true {
            if let e = input.streamError { throw e }
            if input.streamStatus == .atEnd || input.streamStatus == .closed { throw MailError.closed }
            if input.hasBytesAvailable {
                let n = input.read(&chunk, maxLength: chunk.count)
                if n < 0 { throw input.streamError ?? MailError.closed }
                if n == 0 { throw MailError.closed }
                buffer += chunk[0..<n]
                return
            }
            if Date() > deadline { throw MailError.timeout(host) }
            usleep(pollMicroseconds)
        }
    }

    // (4.8.4) Bytes before `head` have been read already. They are dropped now and then, not after every line:
    // shifting everything left after each line made big downloads crawl.

    /// Drops what has been read, once it adds up (or the buffer is empty).
    private func compact() {
        if head == buffer.count { buffer.removeAll(keepingCapacity: true); head = 0 }
        else if head > 262_144 { buffer.removeSubrange(0..<head); head = 0 }
    }

    /// One line, without the CRLF (bytes as Latin-1 characters).
    func readLine() throws -> String {
        var from = head
        while true {
            if let nl = buffer[from...].firstIndex(of: 10) {
                var end = nl
                if end > head && buffer[end - 1] == 13 { end -= 1 }
                let line = latin1(buffer[head..<end])
                head = nl + 1
                compact()
                return line
            }
            from = buffer.count            // already looked through these
            try fill()
        }
    }

    /// Exactly `count` bytes (an IMAP literal).
    func read(count: Int) throws -> Data {
        while buffer.count - head < count { try fill() }
        let out = Data(buffer[head..<head + count])
        head += count
        compact()
        return out
    }
}

// MARK: - Sending mail (SMTP)

enum SMTP {
    /// Sends a finished message. `raw` is the complete email (headers + body).
    static func send(raw: Data, from: String, settings: IMAPSettings, username: String, password: String) throws {
        let recipients = addresses(in: raw, headers: ["to", "cc", "bcc"])
        guard !recipients.isEmpty else { throw MailError.server("No recipients") }

        let implicitTLS = settings.smtpPort == 465
        let s = try MailSocket(host: settings.smtpHost, port: settings.smtpPort, tls: implicitTLS)
        defer { s.close() }

        try expect(s, 220)
        try s.write("EHLO pilotmail.local\r\n")
        try expect(s, 250)
        if !implicitTLS {
            try s.write("STARTTLS\r\n")
            try expect(s, 220)
            try s.startTLS()
            try s.write("EHLO pilotmail.local\r\n")
            try expect(s, 250)
        }
        let auth = Data("\0\(username)\0\(password.filter { !$0.isWhitespace })".utf8).base64EncodedString()
        try s.write("AUTH PLAIN \(auth)\r\n")
        let (code, text) = try reply(s)
        guard code == 235 else { throw MailError.auth("sending: \(text)", tried: [username]) }

        try s.write("MAIL FROM:<\(MIME.address(from))>\r\n")
        try expect(s, 250)
        for r in recipients {
            try s.write("RCPT TO:<\(r)>\r\n")
            let (c, t) = try reply(s)
            guard c == 250 || c == 251 else { throw MailError.server("\(r): \(t)") }
        }
        try s.write("DATA\r\n")
        try expect(s, 354)
        try s.write(dotStuffed(withoutBcc(raw)))
        try s.write("\r\n.\r\n")
        try expect(s, 250)
        try? s.write("QUIT\r\n")
    }

    /// Checks the password works without sending anything.
    static func test(settings: IMAPSettings, username: String, password: String) throws {
        let implicitTLS = settings.smtpPort == 465
        let s = try MailSocket(host: settings.smtpHost, port: settings.smtpPort, tls: implicitTLS)
        defer { s.close() }
        try expect(s, 220)
        try s.write("EHLO pilotmail.local\r\n"); try expect(s, 250)
        if !implicitTLS {
            try s.write("STARTTLS\r\n"); try expect(s, 220)
            try s.startTLS()
            try s.write("EHLO pilotmail.local\r\n"); try expect(s, 250)
        }
        try s.write("AUTH PLAIN \(Data("\0\(username)\0\(password.filter { !$0.isWhitespace })".utf8).base64EncodedString())\r\n")
        let (code, text) = try reply(s)
        guard code == 235 else { throw MailError.auth("sending: \(text)", tried: [username]) }
        try? s.write("QUIT\r\n")
    }

    /// Reads a (possibly multi-line) reply like "250-..." ... "250 OK".
    private static func reply(_ s: MailSocket) throws -> (Int, String) {
        var lines: [String] = []
        while true {
            let line = try s.readLine()
            lines.append(line)
            let chars = Array(line)
            if chars.count < 4 || chars[3] != "-" { break }
        }
        let last = lines.last ?? ""
        return (Int(last.prefix(3)) ?? 0, lines.joined(separator: " "))
    }

    private static func expect(_ s: MailSocket, _ code: Int) throws {
        let (c, t) = try reply(s)
        if c != code { throw MailError.server(t) }
    }

    /// Every address in the To/Cc/Bcc headers.
    static func addresses(in raw: Data, headers names: Set<String>) -> [String] {
        let part = RawMIME.parse(raw)
        let regex: NSRegularExpression
        do { regex = try NSRegularExpression(pattern: "[^\\s<>,;:\"()]+@[^\\s<>,;:\"()]+") }
        catch { fatalError("Invalid email regex: \(error)") }
        var out: [String] = []
        for h in part.headers where names.contains(h.name.lowercased()) {
            for m in regex.matches(in: h.value, range: NSRange(h.value.startIndex..., in: h.value)) {
                if let r = Range(m.range, in: h.value) {
                    let a = String(h.value[r])
                    if !out.contains(where: { $0.caseInsensitiveCompare(a) == .orderedSame }) { out.append(a) }
                }
            }
        }
        return out
    }

    /// Bcc recipients get the message, but must not see the Bcc line.
    static func withoutBcc(_ raw: Data) -> Data {
        let b = [UInt8](raw)
        let headerEnd = RawMIME.find([13, 10, 13, 10], in: b, from: 0) ?? b.count
        var lines = latin1(b[0..<headerEnd]).components(separatedBy: "\r\n")
        var i = 0
        while i < lines.count {
            if lines[i].lowercased().hasPrefix("bcc:") {
                lines.remove(at: i)
                while i < lines.count, let f = lines[i].first, f == " " || f == "\t" { lines.remove(at: i) }
            } else { i += 1 }
        }
        var out = Data(lines.joined(separator: "\r\n").unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) })
        out.append(contentsOf: b[headerEnd...])
        return out
    }

    /// Lines starting with "." get an extra "." (SMTP's rule), and every line ends in CRLF.
    static func dotStuffed(_ data: Data) -> Data {
        var out = [UInt8]()
        out.reserveCapacity(data.count + 1024)
        var atLineStart = true
        var prev: UInt8 = 0
        for c in data {
            if c == 10 && prev != 13 { out.append(13) }
            if atLineStart && c == 46 { out.append(46) }
            out.append(c)
            atLineStart = c == 10
            prev = c
        }
        return Data(out)
    }
}
