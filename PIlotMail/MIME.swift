import Foundation
import UniformTypeIdentifiers

// MARK: - Gmail "full" message JSON

struct GBody: Decodable, Sendable { let size: Int?; let data: String?; let attachmentId: String? }
struct GHeader: Decodable, Sendable { let name: String; let value: String }
struct GPart: Decodable, Sendable {
    let partId: String?
    let mimeType: String?
    let filename: String?
    let headers: [GHeader]?
    let body: GBody?
    let parts: [GPart]?

    func header(_ name: String) -> String? {
        headers?.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}
struct GFullMessage: Decodable, Sendable {
    let id: String
    let threadId: String
    let labelIds: [String]?
    let snippet: String?
    let internalDate: String?
    let payload: GPart?
}

// MARK: - What the app works with

struct AttachmentInfo: Identifiable, Hashable, Sendable, Codable {
    var id: String { "\(messageID)|\(attachmentID)" }
    let messageID: String
    let attachmentID: String
    let filename: String
    let mimeType: String
    let size: Int
}

/// One email, decoded and ready to display.
struct MailMessage: Identifiable, Hashable, Sendable, Codable {
    let id: String              // Gmail message ID
    let threadID: String
    let account: String
    let from: String
    let fromName: String
    let to: String
    let cc: String
    let subject: String
    let date: Date
    let snippet: String
    var unread: Bool             // can change when you mark one message read or unread
    let messageIDHeader: String // RFC "Message-ID", used to thread replies
    let references: String
    let replyTo: String
    var html: String            // always filled; plain-text mail is converted
    let attachments: [AttachmentInfo]
    /// Inline images referenced as cid:... in the HTML, keyed by Content-ID.
    let inline: [String: AttachmentInfo]
    var inlineData: [String: Data] = [:]   // filled in after download
    /// (7.1) A calendar invitation inside the email: its text, or where to download it.
    var calendarText: String? = nil
    var calendarPart: AttachmentInfo? = nil
}

public enum MIME {
    static func decode(_ m: GFullMessage, account: String) -> MailMessage {
        let p = m.payload
        var html: String?
        var text: String?
        var attachments: [AttachmentInfo] = []
        var inline: [String: AttachmentInfo] = [:]
        var calendarText: String?
        var calendarPart: AttachmentInfo?

        func walk(_ part: GPart) {
            let type = (part.mimeType ?? "").lowercased()
            if let subparts = part.parts, !subparts.isEmpty {
                for sp in subparts { walk(sp) }
                return
            }
            let name = part.filename ?? ""
            let cid = part.header("Content-ID")?.trimmingCharacters(in: CharacterSet(charactersIn: "<> "))
            if let attID = part.body?.attachmentId {
                let info = AttachmentInfo(messageID: m.id, attachmentID: attID,
                                          filename: name.isEmpty ? "attachment" : name,
                                          mimeType: type, size: part.body?.size ?? 0)
                if let cid, type.hasPrefix("image/") { inline[cid] = info }
                if !name.isEmpty { attachments.append(info) }
                if type == "text/calendar", calendarPart == nil { calendarPart = info }      // (7.1)
                return
            }
            guard let data = part.body?.data.flatMap(base64url) else { return }
            let str = string(from: data, contentType: part.header("Content-Type"))
            if type == "text/html", html == nil { html = str }
            else if type == "text/plain", text == nil { text = str }
            else if type == "text/calendar", calendarText == nil { calendarText = str }   // (7.1) an invitation
        }
        if let p { walk(p) }

        func h(_ n: String) -> String { p?.header(n) ?? "" }
        let from = h("From")
        var out = MailMessage(
            id: m.id, threadID: m.threadId, account: account,
            from: from, fromName: displayName(from), to: h("To"), cc: h("Cc"),
            subject: h("Subject").isEmpty ? "(no subject)" : h("Subject"),
            date: Date(timeIntervalSince1970: (Double(m.internalDate ?? "0") ?? 0) / 1000),
            snippet: decodeEntities(m.snippet ?? ""),
            unread: m.labelIds?.contains("UNREAD") ?? false,
            messageIDHeader: h("Message-ID").isEmpty ? h("Message-Id") : h("Message-ID"),
            references: h("References"), replyTo: h("Reply-To"),
            html: html ?? textToHTML(text ?? m.snippet ?? ""),
            attachments: attachments, inline: inline)
        out.calendarText = calendarText
        out.calendarPart = calendarPart
        return out
    }

    /// (6.0) The plain-text version of a message, if it has one (for bringing in drafts written elsewhere).
    static func plainPart(_ m: GFullMessage) -> String? {
        func walk(_ part: GPart) -> String? {
            if let kids = part.parts, !kids.isEmpty { return kids.lazy.compactMap(walk).first }
            guard (part.mimeType ?? "").lowercased() == "text/plain", (part.filename ?? "").isEmpty,
                  let data = part.body?.data.flatMap(base64url) else { return nil }
            return string(from: data, contentType: part.header("Content-Type"))
        }
        return m.payload.flatMap(walk)
    }

    // MARK: Building outgoing mail

    public struct OutgoingAttachment: Sendable, Codable, Hashable { public let filename: String; public let data: Data; public init(filename: String, data: Data) { self.filename = filename; self.data = data } }

    /// Builds a raw RFC 2822 message, base64url-encoded the way Gmail's send API wants it.
    /// With `html`, the message carries both a plain-text and a formatted version (4.7).
    static func build(from: String, to: String, cc: String, bcc: String, subject: String, body: String, html: String? = nil,
                      inReplyTo: String?, references: String?, attachments: [OutgoingAttachment]) -> String {
        var lines: [String] = []
        lines.append("From: \(encodeAddresses(from))")      // (8.3) names with accents encoded
        if !to.isEmpty { lines.append("To: \(encodeAddresses(to))") }
        if !cc.isEmpty { lines.append("Cc: \(encodeAddresses(cc))") }
        if !bcc.isEmpty { lines.append("Bcc: \(encodeAddresses(bcc))") }
        lines.append("Subject: \(encodeHeader(subject))")
        if let inReplyTo, !inReplyTo.isEmpty {
            lines.append("In-Reply-To: \(inReplyTo)")
            lines.append("References: \(((references ?? "") + " " + inReplyTo).trimmingCharacters(in: .whitespaces))")
        }
        lines.append("MIME-Version: 1.0")

        let plainPart = [
            "Content-Type: text/plain; charset=UTF-8",
            "Content-Transfer-Encoding: base64",
            "",
            wrap(Data(body.utf8).base64EncodedString())
        ].joined(separator: "\r\n")

        // The text of the message: plain only, or plain + formatted side by side.
        let textPart: String
        if let html {
            let alt = "pilot-alt-\(UUID().uuidString)"
            let page = "<!DOCTYPE html><html><head><meta charset=\"UTF-8\"></head><body>\(html)</body></html>"
            textPart = [
                "Content-Type: multipart/alternative; boundary=\"\(alt)\"",
                "",
                "--\(alt)",
                plainPart,
                "--\(alt)",
                "Content-Type: text/html; charset=UTF-8",
                "Content-Transfer-Encoding: base64",
                "",
                wrap(Data(page.utf8).base64EncodedString()),
                "--\(alt)--"
            ].joined(separator: "\r\n")
        } else {
            textPart = plainPart
        }

        if attachments.isEmpty {
            lines.append(textPart)
        } else {
            let boundary = "pilot-\(UUID().uuidString)"
            lines.append("Content-Type: multipart/mixed; boundary=\"\(boundary)\"")
            lines.append("")
            lines.append("--\(boundary)")
            lines.append(textPart)
            for a in attachments {
                let mime = UTType(filenameExtension: (a.filename as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                lines.append("--\(boundary)")
                lines.append("Content-Type: \(mime); name=\"\(fileNameParameter(a.filename))\"")
                lines.append("Content-Disposition: attachment; filename=\"\(fileNameParameter(a.filename))\"")
                lines.append("Content-Transfer-Encoding: base64")
                lines.append("")
                lines.append(wrap(a.data.base64EncodedString()))
            }
            lines.append("--\(boundary)--")
        }
        let raw = lines.joined(separator: "\r\n")
        return Data(raw.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Helpers

    static func base64url(_ s: String) -> Data? {
        var b = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b.count % 4 != 0 { b += "=" }
        return Data(base64Encoded: b)
    }

    static func string(from data: Data, contentType: String?) -> String {
        // Most mail is UTF-8, and many senders label it wrongly (e.g. "iso-8859-1").
        // Decoding UTF-8 as Latin-1 is what turns "½" into "Â½", so valid UTF-8 always wins.
        if let s = String(data: data, encoding: .utf8) { return s }
        if let ct = contentType?.lowercased(), let r = ct.range(of: "charset=") {
            let cs = ct[r.upperBound...].split(separator: ";").first.map(String.init)?
                .trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) ?? "utf-8"
            let cf = CFStringConvertIANACharSetNameToEncoding(cs as CFString)
            if cf != kCFStringEncodingInvalidId {
                let enc = String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cf))
                if let s = String(data: data, encoding: enc) { return s }
            }
        }
        return String(data: data, encoding: .windowsCP1252) ?? String(decoding: data, as: UTF8.self)
    }

    static func textToHTML(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return "<div style=\"white-space:pre-wrap;font-family:-apple-system,sans-serif\">\(escaped)</div>"
    }


    // MARK: Addresses (8.3)

    /// "Lee, Sam" <sam@x.com>, pat@y.com → two people. Commas inside quotes or <…> don't split.
    /// `keepEmpty` keeps a trailing empty piece (for "what are you typing after the last comma").
    static func splitAddressList(_ field: String, keepEmpty: Bool = false) -> [String] {
        var out: [String] = []
        var current = ""
        var quoted = false, angled = false
        for ch in field {
            switch ch {
            case "\"": quoted.toggle(); current.append(ch)
            case "<" where !quoted: angled = true; current.append(ch)
            case ">" where !quoted: angled = false; current.append(ch)
            case ",", ";":
                if quoted || angled { current.append(ch) } else { out.append(current); current = "" }
            default: current.append(ch)
            }
        }
        out.append(current)
        let trimmed = out.map { $0.trimmingCharacters(in: .whitespaces) }
        if keepEmpty { return trimmed }
        return trimmed.filter { !$0.isEmpty }
    }

    /// An address line as email needs it: names with accents etc. encoded, names with commas quoted.
    static func encodeAddresses(_ field: String) -> String {
        splitAddressList(field).map { one -> String in
            guard let lt = one.firstIndex(of: "<"), one.contains(">") else { return one }
            let addr = address(one)
            var name = String(one[..<lt]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("\""), name.hasSuffix("\""), name.count >= 2 { name = String(name.dropFirst().dropLast()) }
            name = name.replacingOccurrences(of: "\\\"", with: "\"").filter { $0 != "\r" && $0 != "\n" }
            guard !name.isEmpty else { return "<\(addr)>" }
            if !name.allSatisfy(\.isASCII) { return "\(encodeHeader(name)) <\(addr)>" }
            if name.contains(where: { ",;:\"()<>@[]\\.".contains($0) }) {
                let escaped = name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
                return "\"\(escaped)\" <\(addr)>"
            }
            return "\(name) <\(addr)>"
        }
        .joined(separator: ", ")
    }

    /// A file name inside filename="…": no quotes, backslashes or line breaks, then encoded if needed.
    static func fileNameParameter(_ name: String) -> String {
        encodeHeader(name.filter { $0 != "\"" && $0 != "\\" && $0 != "\r" && $0 != "\n" })
    }

    static func encodeHeader(_ s: String) -> String {
        if s.allSatisfy({ $0.isASCII }) { return s }
        return "=?UTF-8?B?\(Data(s.utf8).base64EncodedString())?="
    }

    static func wrap(_ s: String) -> String {
        var out: [String] = []
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 76, limitedBy: s.endIndex) ?? s.endIndex
            out.append(String(s[i..<j]))
            i = j
        }
        return out.joined(separator: "\r\n")
    }

    static func displayName(_ from: String) -> String {
        if let lt = from.firstIndex(of: "<") {
            let name = from[..<lt].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            if !name.isEmpty { return name }
        }
        return from
    }

    /// Just the address part of "Name <address>".
    static func address(_ from: String) -> String {
        if let lt = from.firstIndex(of: "<"), let gt = from.firstIndex(of: ">"), lt < gt {
            return String(from[from.index(after: lt)..<gt])
        }
        return from.trimmingCharacters(in: .whitespaces)
    }

    static func decodeEntities(_ s: String) -> String {
        s.replacingOccurrences(of: "&#39;", with: "'")
         .replacingOccurrences(of: "&quot;", with: "\"")
         .replacingOccurrences(of: "&amp;", with: "&")
         .replacingOccurrences(of: "&lt;", with: "<")
         .replacingOccurrences(of: "&gt;", with: ">")
    }

    /// Rough plain text of an HTML body, for the AI and for quoting in replies.
    static func plainText(_ html: String) -> String {
        var s = html
        for tag in ["style", "script", "head"] {
            while let r = s.range(of: "<\(tag)[\\s\\S]*?</\(tag)>", options: [.regularExpression, .caseInsensitive]) {
                s.removeSubrange(r)
            }
        }
        s = s.replacingOccurrences(of: "<br\\s*/?>|</p>|</div>|</tr>|</li>", with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = decodeEntities(s).replacingOccurrences(of: "&nbsp;", with: " ")
        s = s.replacingOccurrences(of: "\n\\s*\n\\s*\n+", with: "\n\n", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
