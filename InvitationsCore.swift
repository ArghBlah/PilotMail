import Foundation

// MARK: - Calendar Invitations & Events from Email Core (Cross-platform, shared by macOS & iOS)

struct Invitation: Equatable, Sendable {
    enum Answer: String, Sendable {
        case accepted = "ACCEPTED", tentative = "TENTATIVE", declined = "DECLINED", unanswered = "NEEDS-ACTION"

        var google: String {
            switch self {
            case .accepted: "accepted"
            case .tentative: "tentative"
            case .declined: "declined"
            case .unanswered: "needsAction"
            }
        }

        var word: String {
            switch self {
            case .accepted: "Accepted"
            case .tentative: "Maybe"
            case .declined: "Declined"
            case .unanswered: "Not answered"
            }
        }

        init(google: String?) {
            switch google {
            case "accepted": self = .accepted
            case "tentative": self = .tentative
            case "declined": self = .declined
            default: self = .unanswered
            }
        }
    }

    struct Person: Equatable, Sendable {
        let email: String
        let name: String
        let answer: Answer
        var label: String { name.isEmpty ? email : name }
    }

    var method = "REQUEST"            // REQUEST, CANCEL, REPLY, PUBLISH
    var uid = ""
    var sequence = 0
    var title = "(no title)"
    var start = Date()
    var end = Date()
    var allDay = false
    var location = ""
    var notes = ""
    var repeats = false
    var cancelled = false
    var organizer: Person?
    var attendees: [Person] = []
    /// The original lines, copied into a reply exactly as they came.
    var rawStart = "", rawEnd = "", rawOrganizer = "", rawRecurrenceID = ""

    var isCancellation: Bool { method == "CANCEL" || cancelled }
    var isReply: Bool { method == "REPLY" }

    func me(_ account: String) -> Person? { attendees.first { $0.email == account.lowercased() } }
    func organizedBy(_ account: String) -> Bool { organizer?.email == account.lowercased() }

    /// All-day ends in invitations are the day after; event editors want the last day.
    var shownEnd: Date {
        allDay ? Calendar.current.date(byAdding: .day, value: -1, to: end) ?? end : end
    }

    var whenText: String {
        let cal = Calendar.current
        if allDay {
            let last = cal.date(byAdding: .day, value: -1, to: end) ?? end
            return cal.isDate(start, inSameDayAs: last) || last < start
                ? start.formatted(.dateTime.weekday(.wide).month().day()) + " · all day"
                : "\(start.formatted(.dateTime.month().day())) – \(last.formatted(.dateTime.month().day()))"
        }
        let day = start.formatted(.dateTime.weekday(.wide).month().day())
        let from = start.formatted(date: .omitted, time: .shortened)
        let to = cal.isDate(start, inSameDayAs: end) ? end.formatted(date: .omitted, time: .shortened)
                                                     : end.formatted(.dateTime.month().day().hour().minute())
        return "\(day) · \(from) – \(to)"
    }
}

// MARK: Reading & writing .ics

enum ICS {
    static func parse(_ text: String) -> Invitation? {
        var lines: [String] = []
        for raw in text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            if (raw.hasPrefix(" ") || raw.hasPrefix("\t")), !lines.isEmpty { lines[lines.count - 1] += raw.dropFirst() }
            else if !raw.isEmpty { lines.append(raw) }
        }
        var inv = Invitation()
        var inEvent = false, sawEvent = false, depth = 0
        var duration: TimeInterval?
        for line in lines {
            let (name, params, value) = split(line)
            switch name {
            case "METHOD" where !inEvent: inv.method = value.uppercased()
            case "BEGIN":
                if value.uppercased() == "VEVENT" && !sawEvent { inEvent = true; sawEvent = true }
                else if inEvent { depth += 1 }
            case "END":
                if inEvent && depth > 0 { depth -= 1 }
                else if inEvent && value.uppercased() == "VEVENT" { inEvent = false }
            default:
                guard inEvent, depth == 0 else { continue }
                switch name {
                case "UID": inv.uid = value
                case "SEQUENCE": inv.sequence = Int(value) ?? 0
                case "SUMMARY": inv.title = unescape(value)
                case "LOCATION": inv.location = unescape(value)
                case "DESCRIPTION": inv.notes = unescape(value)
                case "STATUS": inv.cancelled = value.uppercased() == "CANCELLED"
                case "RRULE": inv.repeats = true
                case "RECURRENCE-ID": inv.rawRecurrenceID = line
                case "DURATION": duration = parseDuration(value)
                case "DTSTART":
                    inv.rawStart = line
                    if let r = date(value, params) { inv.start = r.0; inv.allDay = r.1 }
                case "DTEND":
                    inv.rawEnd = line
                    if let r = date(value, params) { inv.end = r.0 }
                case "ORGANIZER":
                    inv.rawOrganizer = line
                    inv.organizer = person(value, params)
                case "ATTENDEE":
                    if let p = person(value, params) { inv.attendees.append(p) }
                default: break
                }
            }
        }
        guard sawEvent, !inv.uid.isEmpty, !inv.rawStart.isEmpty else { return nil }
        if inv.rawEnd.isEmpty {
            inv.end = inv.start.addingTimeInterval(duration ?? (inv.allDay ? 86400 : 3600))
        }
        return inv
    }

    static func split(_ line: String) -> (String, [String: String], String) {
        var inQuotes = false, colon: String.Index?
        for i in line.indices {
            if line[i] == "\"" { inQuotes.toggle() }
            else if line[i] == ":" && !inQuotes { colon = i; break }
        }
        guard let colon else { return (line.uppercased(), [:], "") }
        let head = line[..<colon], value = String(line[line.index(after: colon)...])
        let parts = head.split(separator: ";").map(String.init)
        var params: [String: String] = [:]
        for p in parts.dropFirst() {
            let kv = p.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { params[kv[0].uppercased()] = kv[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
        }
        return ((parts.first ?? "").uppercased(), params, value)
    }

    static func unescape(_ s: String) -> String {
        var out = "", esc = false
        for c in s {
            if esc {
                switch c { case "n", "N": out.append("\n"); default: out.append(c) }
                esc = false
            } else if c == "\\" { esc = true } else { out.append(c) }
        }
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func person(_ value: String, _ params: [String: String]) -> Invitation.Person? {
        var email = value
        if email.lowercased().hasPrefix("mailto:") { email = String(email.dropFirst(7)) }
        email = email.trimmingCharacters(in: .whitespaces).lowercased()
        guard email.contains("@") else { return nil }
        return .init(email: email, name: params["CN"] ?? "",
                     answer: Invitation.Answer(rawValue: (params["PARTSTAT"] ?? "").uppercased()) ?? .unanswered)
    }

    private static func date(_ value: String, _ params: [String: String]) -> (Date, Bool)? {
        let v = value.trimmingCharacters(in: .whitespaces)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        if params["VALUE"]?.uppercased() == "DATE" || v.count == 8 {
            f.dateFormat = "yyyyMMdd"
            f.timeZone = .current
            return f.date(from: String(v.prefix(8))).map { ($0, true) }
        }
        f.dateFormat = "yyyyMMdd'T'HHmmss"
        if v.hasSuffix("Z") { f.timeZone = TimeZone(identifier: "UTC") }
        else if let tz = params["TZID"] { f.timeZone = zone(tz) }
        else { f.timeZone = .current }
        return f.date(from: String(v.prefix(15))).map { ($0, false) }
    }

    static func zone(_ id: String) -> TimeZone {
        if let tz = TimeZone(identifier: id) { return tz }
        let s = id.lowercased()
        let guesses: [(String, String)] = [
            ("pacific", "America/Los_Angeles"), ("mountain", "America/Denver"), ("central america", "America/Guatemala"),
            ("central standard", "America/Chicago"), ("central time", "America/Chicago"), ("eastern", "America/New_York"),
            ("atlantic", "America/Halifax"), ("alaska", "America/Anchorage"), ("hawaii", "Pacific/Honolulu"),
            ("gmt standard", "Europe/London"), ("greenwich", "Europe/London"), ("london", "Europe/London"),
            ("w. europe", "Europe/Berlin"), ("romance", "Europe/Paris"), ("central europe", "Europe/Budapest"),
            ("e. europe", "Europe/Bucharest"), ("fle", "Europe/Helsinki"), ("russian", "Europe/Moscow"),
            ("india", "Asia/Kolkata"), ("china", "Asia/Shanghai"), ("tokyo", "Asia/Tokyo"), ("korea", "Asia/Seoul"),
            ("singapore", "Asia/Singapore"), ("aus eastern", "Australia/Sydney"), ("e. australia", "Australia/Brisbane"),
            ("new zealand", "Pacific/Auckland"), ("utc", "UTC")
        ]
        for (k, z) in guesses where s.contains(k) { if let tz = TimeZone(identifier: z) { return tz } }
        return .current
    }

    private static func parseDuration(_ s: String) -> TimeInterval? {
        var total: TimeInterval = 0, num = ""
        for c in s.uppercased() {
            if c.isNumber { num.append(c); continue }
            let n = Double(num) ?? 0
            switch c {
            case "W": total += n * 604800
            case "D": total += n * 86400
            case "H": total += n * 3600
            case "M": total += n * 60
            case "S": total += n
            default: break
            }
            num = ""
        }
        return total > 0 ? total : nil
    }

    static func fold(_ line: String) -> String {
        var out: [String] = [], rest = Substring(line)
        while rest.count > 73 { out.append(String(rest.prefix(73))); rest = rest.dropFirst(73) }
        out.append(String(rest))
        return out.joined(separator: "\r\n ")
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Standard iTIP METHOD:REPLY email, base64url-encoded for MailService.send.
    static func replyEmail(_ a: Invitation.Answer, inv: Invitation, from me: String, to organizer: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        func oneLine(_ s: String) -> String {
            let unfolded = s.replacingOccurrences(of: "\r\n ", with: "").replacingOccurrences(of: "\r\n\t", with: "")
                .replacingOccurrences(of: "\n ", with: "").replacingOccurrences(of: "\n\t", with: "")
            return unfolded.filter { $0 != "\r" && $0 != "\n" }
        }
        let myName = oneLine(inv.me(me)?.name ?? "").replacingOccurrences(of: "\"", with: "")
        var cal = ["BEGIN:VCALENDAR", "PRODID:-//Pilot Mail//EN", "VERSION:2.0", "METHOD:REPLY", "BEGIN:VEVENT",
                   "UID:\(oneLine(inv.uid))", "DTSTAMP:\(f.string(from: Date()))", "SEQUENCE:\(inv.sequence)",
                   oneLine(inv.rawStart)]
        if !inv.rawEnd.isEmpty { cal.append(oneLine(inv.rawEnd)) }
        if !inv.rawRecurrenceID.isEmpty { cal.append(oneLine(inv.rawRecurrenceID)) }
        cal.append("SUMMARY:\(ICS.escape(inv.title))")
        if !inv.rawOrganizer.isEmpty { cal.append(oneLine(inv.rawOrganizer)) }
        cal.append("ATTENDEE;PARTSTAT=\(a.rawValue)\(myName.isEmpty ? "" : ";CN=\"\(myName)\""):mailto:\(oneLine(me))")
        cal += ["END:VEVENT", "END:VCALENDAR"]
        let ics = cal.map(ICS.fold).joined(separator: "\r\n") + "\r\n"

        let verb = a == .accepted ? "accepted" : a == .tentative ? "might come to" : "declined"
        let text = "\(me) has \(verb) “\(inv.title)” (\(inv.whenText))."
        let b = "pilot-inv-\(UUID().uuidString)"
        let raw = [
            "From: \(me)", "To: \(organizer)",
            "Subject: \(MIME.encodeHeader("\(a == .tentative ? "Tentative" : a.word): \(inv.title)"))",
            "MIME-Version: 1.0",
            "Content-Type: multipart/alternative; boundary=\"\(b)\"", "",
            "--\(b)", "Content-Type: text/plain; charset=UTF-8", "Content-Transfer-Encoding: base64", "",
            MIME.wrap(Data(text.utf8).base64EncodedString()),
            "--\(b)", "Content-Type: text/calendar; charset=UTF-8; method=REPLY", "Content-Transfer-Encoding: base64", "",
            MIME.wrap(Data(ics.utf8).base64EncodedString()),
            "--\(b)--"
        ].joined(separator: "\r\n")
        return Data(raw.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension MailMessage {
    /// Whether this email might carry an invitation (worth looking for one).
    var mayBeInvitation: Bool {
        calendarText != nil || calendarPart != nil
            || attachments.contains { $0.mimeType.hasPrefix("text/calendar") || $0.filename.lowercased().hasSuffix(".ics") }
    }
}

/// Shared persistence for answers given in Pilot Mail ("uid" → ACCEPTED/TENTATIVE/DECLINED).
@MainActor
enum InviteAnswerStore {
    private static let answersKey = "inviteAnswers"

    static func saved(_ uid: String) -> Invitation.Answer? {
        (UserDefaults.standard.dictionary(forKey: answersKey)?[uid] as? String).flatMap(Invitation.Answer.init(rawValue:))
    }

    static func remember(_ a: Invitation.Answer, _ uid: String) {
        var d = UserDefaults.standard.dictionary(forKey: answersKey) ?? [:]
        d[uid] = a.rawValue
        if d.count > 500, let firstKey = d.keys.first { d.removeValue(forKey: firstKey) }
        UserDefaults.standard.set(d, forKey: answersKey)
    }
}

// Google Calendar invitation API shapes (shared).
struct GoogleGuest: Codable, Sendable {
    var email: String?
    var displayName: String?
    var responseStatus: String?
    var optional: Bool?
    var organizer: Bool?
    var resource: Bool?
    var comment: String?
    var additionalGuests: Int?
    var isSelf: Bool?

    enum CodingKeys: String, CodingKey {
        case email, displayName, responseStatus, optional, organizer, resource, comment, additionalGuests
        case isSelf = "self"
    }

    init(email: String, responseStatus: String) {
        self.email = email
        self.responseStatus = responseStatus
    }
}

struct GoogleInvite: Decodable, Sendable {
    let id: String
    let status: String?
    let attendees: [GoogleGuest]?
}

struct GoogleInviteList: Decodable, Sendable { let items: [GoogleInvite]? }
struct GuestPatch: Encodable, Sendable { let attendees: [GoogleGuest] }
struct GuestEventBody: Encodable, Sendable {
    let summary: String
    let description: String
    let location: String
    let start: GTime
    let end: GTime
    let recurrence: [String]?
    let attendees: [GoogleGuest]
}

// MARK: Events from email

struct EventPrefill: Identifiable, Equatable {
    let id = UUID()
    var title: String
    var start: Date
    var end: Date
    var allDay: Bool
    var location: String
    var notes: String
    var guests: [String]          // addresses of the people on the email (not you)
    var guestNames: [String]

    static func from(_ m: MailMessage) -> EventPrefill {
        let text = MIME.plainText(m.html)
        var title = m.subject
        while let r = title.range(of: #"^\s*(re|fwd?|aw|sv):\s*"#, options: [.regularExpression, .caseInsensitive]) {
            title.removeSubrange(r)
        }
        if title == "(no subject)" { title = "" }

        let cal = Calendar.current
        var start: Date?, length: TimeInterval = 3600, allDay = false, location = ""
        let types: NSTextCheckingResult.CheckingType = [.date, .address]
        if let det = try? NSDataDetector(types: types.rawValue) {
            let ns = text as NSString
            for match in det.matches(in: text, range: NSRange(location: 0, length: min(ns.length, 6000))) {
                if match.resultType == .date, start == nil, let d = match.date, d > cal.startOfDay(for: Date()) {
                    let words = ns.substring(with: match.range).lowercased()
                    let hasTime = words.contains(":") || words.contains("am") || words.contains("pm") || words.contains("noon")
                        || words.range(of: #"\d\s*h"#, options: .regularExpression) != nil
                    start = hasTime ? d : cal.startOfDay(for: d)
                    allDay = !hasTime
                    if match.duration > 0 { length = match.duration }
                } else if match.resultType == .address, location.isEmpty {
                    location = ns.substring(with: match.range).replacingOccurrences(of: "\n", with: ", ")
                }
            }
        }
        let s = start ?? cal.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? Date()

        let me = m.account.lowercased()
        var guests: [String] = [], names: [String] = []
        for field in [m.from, m.to, m.cc] {
            for one in MIME.splitAddressList(field) {
                let a = MIME.address(String(one)).lowercased()
                guard a.contains("@"), a != me, !guests.contains(a), !a.contains("noreply"), !a.contains("no-reply") else { continue }
                guests.append(a)
                let n = MIME.displayName(String(one))
                names.append(n.isEmpty ? a : n)
            }
        }
        let snippet = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(600))
        let notes = "From \(m.fromName.isEmpty ? MIME.address(m.from) : m.fromName), \(m.date.formatted(date: .abbreviated, time: .shortened)):\n\n\(snippet)"
        return EventPrefill(title: title, start: s, end: s.addingTimeInterval(allDay ? 0 : length), allDay: allDay,
                            location: location, notes: notes, guests: Array(guests.prefix(25)), guestNames: Array(names.prefix(25)))
    }
}
