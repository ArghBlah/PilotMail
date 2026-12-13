import Foundation

/// Reads a raw email (the RFC 822 / MIME text that IMAP servers send) into the same shape
/// Gmail's API returns, so `MIME.decode` can turn it into a `MailMessage` exactly as it does for Gmail.
/// Works on bytes, since emails mix encodings freely.
enum RawMIME {
    struct Part {
        var headers: [(name: String, value: String)] = []
        var body: [UInt8] = []          // still transfer-encoded (base64, quoted-printable…)
        var children: [Part] = []

        func header(_ n: String) -> String? {
            headers.first { $0.name.caseInsensitiveCompare(n) == .orderedSame }?.value
        }
        var type: String {
            (header("Content-Type") ?? "text/plain").split(separator: ";").first
                .map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? "text/plain"
        }
        var params: [String: String] { RawMIME.params(header("Content-Type") ?? "") }
        var filename: String {
            let disp = RawMIME.params(header("Content-Disposition") ?? "")
            return disp["filename"] ?? params["name"] ?? ""
        }
        var isAttachment: Bool {
            let disp = (header("Content-Disposition") ?? "").lowercased()
            return disp.hasPrefix("attachment") || !filename.isEmpty || !type.hasPrefix("text/")
        }
        /// The body with its transfer encoding undone.
        var decoded: Data {
            switch (header("Content-Transfer-Encoding") ?? "").trimmingCharacters(in: .whitespaces).lowercased() {
            case "base64":
                return Data(base64Encoded: String(decoding: body, as: UTF8.self), options: .ignoreUnknownCharacters) ?? Data()
            case "quoted-printable":
                return RawMIME.quotedPrintable(body)
            default:
                return Data(body)
            }
        }
    }

    // MARK: Parsing

    static func parse(_ data: Data) -> Part { parsePart([UInt8](data)) }

    private static func parsePart(_ b: [UInt8]) -> Part {
        var part = Part()
        // Where the headers end: the first blank line.
        var headerEnd = b.count, bodyStart = b.count
        if b.starts(with: [13, 10]) { headerEnd = 0; bodyStart = 2 }
        else if b.first == 10 { headerEnd = 0; bodyStart = 1 }
        else {
            let crlf = find([13, 10, 13, 10], in: b, from: 0)
            let lf = find([10, 10], in: b, from: 0)
            if let c = crlf, lf == nil || c < lf! { headerEnd = c; bodyStart = c + 4 }
            else if let l = lf { headerEnd = l; bodyStart = l + 2 }
        }
        part.headers = parseHeaders(Array(b[0..<headerEnd]))
        let body = bodyStart < b.count ? Array(b[bodyStart...]) : []

        if part.type.hasPrefix("multipart/"), let boundary = part.params["boundary"], !boundary.isEmpty {
            part.children = splitMultipart(body, boundary: boundary).map(parsePart)
        } else {
            part.body = body
        }
        return part
    }

    private static func parseHeaders(_ b: [UInt8]) -> [(name: String, value: String)] {
        let text = latin1(b.filter { $0 != 13 })
        var lines: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            if let first = line.first, first == " " || first == "\t", !lines.isEmpty {
                lines[lines.count - 1] += " " + line.trimmingCharacters(in: .whitespaces)
            } else {
                lines.append(String(line))
            }
        }
        return lines.compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            return (name, decodeHeaderValue(raw))
        }
    }

    private static func splitMultipart(_ body: [UInt8], boundary: String) -> [[UInt8]] {
        let delim = Array(("--" + boundary).utf8)
        var out: [[UInt8]] = []
        var idx = findAtLineStart(delim, in: body, from: 0)
        while let start = idx {
            var after = start + delim.count
            if after + 1 < body.count && body[after] == 45 && body[after + 1] == 45 { break }   // closing "--"
            while after < body.count && body[after] != 10 { after += 1 }
            after += 1
            guard after <= body.count else { break }
            let next = findAtLineStart(delim, in: body, from: after)
            var end = next ?? body.count
            if end > after && body[end - 1] == 10 { end -= 1; if end > after && body[end - 1] == 13 { end -= 1 } }
            out.append(Array(body[after..<max(after, end)]))
            idx = next
        }
        return out
    }

    // MARK: Turning it into Gmail's shape

    /// Builds a Gmail-style message so `MIME.decode` can read it.
    /// Attachments get their part number (e.g. "2.1") as their attachment ID.
    static func gmailShape(_ raw: Data, id: String, threadID: String, unread: Bool, date: Date) -> GFullMessage {
        let root = parse(raw)
        var snippetText: String?

        func convert(_ p: Part, path: String) -> GPart {
            let headers = p.headers.map { GHeader(name: $0.name, value: $0.value) }
            if !p.children.isEmpty {
                let kids = p.children.enumerated().map { i, c in convert(c, path: path.isEmpty ? "\(i + 1)" : "\(path).\(i + 1)") }
                return GPart(partId: path, mimeType: p.type, filename: "", headers: headers, body: nil, parts: kids)
            }
            let data = p.decoded
            if p.isAttachment {
                var name = p.filename
                if name.isEmpty && p.type == "message/rfc822" { name = "message.eml" }
                return GPart(partId: path, mimeType: p.type, filename: name, headers: headers,
                             body: GBody(size: data.count, data: nil, attachmentId: path.isEmpty ? "0" : path), parts: nil)
            }
            if snippetText == nil {
                let s = MIME.string(from: data, contentType: p.header("Content-Type"))
                snippetText = p.type == "text/html" ? MIME.plainText(s) : s
            }
            return GPart(partId: path, mimeType: p.type, filename: "", headers: headers,
                         body: GBody(size: data.count, data: data.base64EncodedString(), attachmentId: nil), parts: nil)
        }

        let payload = convert(root, path: "")
        let snippet = (snippetText ?? "").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            .joined(separator: " ").prefix(200)
        return GFullMessage(id: id, threadId: threadID, labelIds: unread ? ["UNREAD"] : [],
                            snippet: String(snippet), internalDate: String(Int(date.timeIntervalSince1970 * 1000)),
                            payload: payload)
    }

    /// The decoded contents of one part (for downloading an attachment). "0" means the whole message body.
    static func partData(_ raw: Data, path: String) -> Data? {
        var p = parse(raw)
        if path != "0" {
            for n in path.split(separator: ".").compactMap({ Int($0) }) {
                guard n >= 1 && n <= p.children.count else { return nil }
                p = p.children[n - 1]
            }
        }
        return p.decoded
    }

    // MARK: Preview lines (6.0)

    /// The preview line shown under a conversation, from an email's Content-Type headers plus the first few KB
    /// of its body. The body is usually cut off part-way, so this forgives unfinished parts, tags and base64.
    static func previewText(headers: Data, body: Data) -> String {
        var h = [UInt8](headers)
        while let last = h.last, last == 13 || last == 10 { h.removeLast() }
        let raw = h + [13, 10, 13, 10] + [UInt8](body)
        let root = parsePart(h.isEmpty ? [13, 10] + [UInt8](body) : raw)

        // The first plain-text part, or failing that the first HTML part.
        func find(_ p: Part, _ type: String) -> Part? {
            if !p.children.isEmpty { return p.children.lazy.compactMap { find($0, type) }.first }
            return p.type == type && !p.isAttachment ? p : nil
        }
        guard let part = find(root, "text/plain") ?? find(root, "text/html") else { return "" }

        var data: Data
        if (part.header("Content-Transfer-Encoding") ?? "").trimmingCharacters(in: .whitespaces).lowercased() == "base64" {
            var chars = part.body.filter { ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 43 || $0 == 47 }
            chars.removeLast(chars.count % 4)               // cut off mid-way: drop the unfinished group
            data = Data(base64Encoded: Data(chars)) ?? Data()
        } else {
            data = part.decoded
        }
        var text = MIME.string(from: data, contentType: part.header("Content-Type"))
        if part.type == "text/html" {
            // An unfinished <style> or <head> block would otherwise show up as code.
            for tag in ["<style", "<head", "<script"] {
                if let r = text.range(of: tag, options: .caseInsensitive),
                   text.range(of: "</" + String(tag.dropFirst()), options: .caseInsensitive, range: r.upperBound..<text.endIndex) == nil {
                    text = String(text[..<r.lowerBound])
                }
            }
            if let lt = text.lastIndex(of: "<"), !text[lt...].contains(">") { text = String(text[..<lt]) }
            text = MIME.plainText(text)
        }
        // Your words, not the quoted message underneath.
        var kept: [String] = []
        for line in text.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix(">") { continue }
            if t.hasSuffix("wrote:") || t.hasPrefix("-----Original Message") || t.hasPrefix("---------- Forwarded") { break }
            kept.append(t)
        }
        return kept.joined(separator: " ").components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
            .joined(separator: " ").prefix(200).description
    }

    // MARK: Threading

    /// A clean message ID: no angle brackets, no "|" (the app uses "|" to separate account and thread).
    static func cleanID(_ s: String) -> String {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "<> \t")).replacingOccurrences(of: "|", with: "_")
    }

    /// The first message in a conversation, found from the References / In-Reply-To headers.
    /// Every reply in a conversation points back to the same first message, so this groups them.
    static func threadRoot(messageID: String, references: String, inReplyTo: String) -> String {
        if let first = ids(in: references).first { return first }
        if let parent = ids(in: inReplyTo).first { return parent }
        return cleanID(messageID)
    }

    static func ids(in header: String) -> [String] {
        var out: [String] = []
        var rest = Substring(header)
        while let lt = rest.firstIndex(of: "<"), let gt = rest[lt...].firstIndex(of: ">") {
            out.append(cleanID(String(rest[rest.index(after: lt)..<gt])))
            rest = rest[rest.index(after: gt)...]
        }
        return out
    }

    // MARK: Header helpers

    /// Header parameters, e.g. boundary="abc"; filename*=UTF-8''r%C3%A9sum%C3%A9.pdf
    static func params(_ header: String) -> [String: String] {
        var out: [String: String] = [:]
        var pieces: [(key: String, value: String, encoded: Bool)] = []
        var current = "", inQuote = false
        var segments: [String] = []
        for ch in header {
            if ch == "\"" { inQuote.toggle(); current.append(ch); continue }
            if ch == ";" && !inQuote { segments.append(current); current = ""; continue }
            current.append(ch)
        }
        segments.append(current)
        for seg in segments.dropFirst() {
            guard let eq = seg.firstIndex(of: "=") else { continue }
            var key = seg[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var value = seg[seg.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\"") && value.hasSuffix("\"") && value.count >= 2 { value = String(value.dropFirst().dropLast()) }
            let encoded = key.hasSuffix("*")
            if encoded { key.removeLast() }
            pieces.append((key, value, encoded))
        }
        // Join continuations like filename*0=, filename*1= (RFC 2231).
        var joined: [String: (String, Bool)] = [:]
        for p in pieces {
            let base = p.key.split(separator: "*").first.map(String.init) ?? p.key
            let prev = joined[base]
            joined[base] = ((prev?.0 ?? "") + p.value, (prev?.1 ?? false) || p.encoded)
        }
        for (k, v) in joined {
            if v.1 {
                // charset'language'percent-encoded
                let parts = v.0.split(separator: "'", maxSplits: 2, omittingEmptySubsequences: false)
                let text = parts.count == 3 ? String(parts[2]) : v.0
                out[k] = text.removingPercentEncoding ?? text
            } else {
                out[k] = v.0
            }
        }
        return out
    }

    private static let encodedWordRegex = try? NSRegularExpression(pattern: "=\\?([^?]+)\\?([bBqQ])\\?([^?]*)\\?=")

    /// Undoes header encodings: raw UTF-8 bytes, and =?UTF-8?B?...?= / =?iso-8859-1?Q?...?= words.
    static func decodeHeaderValue(_ raw: String) -> String {
        // Header bytes arrive as Latin-1 characters; many senders actually put UTF-8 there.
        let bytes = raw.unicodeScalars.map { UInt8(truncatingIfNeeded: $0.value) }
        var s = String(bytes: bytes, encoding: .utf8) ?? raw
        guard s.contains("=?") else { return s }
        // Spaces between two encoded words don't count.
        s = s.replacingOccurrences(of: "\\?=\\s+=\\?", with: "?==?", options: .regularExpression)
        guard let regex = Self.encodedWordRegex else { return s }
        var result = ""
        var last = s.startIndex
        for m in regex.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
            guard let whole = Range(m.range, in: s), let csR = Range(m.range(at: 1), in: s),
                  let encR = Range(m.range(at: 2), in: s), let txtR = Range(m.range(at: 3), in: s) else { continue }
            result += s[last..<whole.lowerBound]
            let text = String(s[txtR])
            let data: Data
            if s[encR].lowercased() == "b" {
                data = Data(base64Encoded: text, options: .ignoreUnknownCharacters)
                    ?? Data(base64Encoded: text + String(repeating: "=", count: (4 - text.count % 4) % 4)) ?? Data()
            } else {
                data = quotedPrintable(Array(text.replacingOccurrences(of: "_", with: " ").utf8))
            }
            result += decode(data, charset: String(s[csR]))
            last = whole.upperBound
        }
        result += s[last...]
        return result
    }

    static func decode(_ data: Data, charset: String) -> String {
        let cs = charset.split(separator: "*").first.map(String.init) ?? charset   // strip RFC 2231 language
        let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
        if cf != kCFStringEncodingInvalidId,
           let s = String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))) {
            return s
        }
        return String(data: data, encoding: .utf8) ?? latin1(data)
    }

    static func quotedPrintable(_ b: [UInt8]) -> Data {
        var out = [UInt8]()
        out.reserveCapacity(b.count)
        var i = 0
        func hex(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 65...70: return c - 55
            case 97...102: return c - 87
            default: return nil
            }
        }
        while i < b.count {
            let c = b[i]
            if c == 61 {   // "="
                if i + 1 < b.count && b[i + 1] == 10 { i += 2; continue }                          // soft break (LF)
                if i + 2 < b.count && b[i + 1] == 13 && b[i + 2] == 10 { i += 3; continue }         // soft break (CRLF)
                if i + 2 < b.count, let h = hex(b[i + 1]), let l = hex(b[i + 2]) { out.append(h << 4 | l); i += 3; continue }
            }
            out.append(c)
            i += 1
        }
        return Data(out)
    }

    // MARK: Byte search

    static func find(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        guard !needle.isEmpty, hay.count >= needle.count, from <= hay.count - needle.count else { return nil }
        let first = needle[0]
        var i = from
        let lastStart = hay.count - needle.count
        while i <= lastStart {
            if hay[i] == first {
                var j = 1
                while j < needle.count && hay[i + j] == needle[j] { j += 1 }
                if j == needle.count { return i }
            }
            i += 1
        }
        return nil
    }

    private static func findAtLineStart(_ needle: [UInt8], in hay: [UInt8], from: Int) -> Int? {
        var start = from
        while let i = find(needle, in: hay, from: start) {
            if i == 0 || hay[i - 1] == 10 { return i }
            start = i + 1
        }
        return nil
    }
}


/// Reads bytes one-to-one as Latin-1 characters (never fails, never loses a byte).
func latin1<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
    var v = String.UnicodeScalarView()
    for b in bytes { v.append(Unicode.Scalar(b)) }
    return String(v)
}
