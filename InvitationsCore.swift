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

// MARK: - Conference Links & Passcodes Detector (Shared macOS & iOS)

enum ConferencePlatform: String, Codable, Hashable, Sendable {
    case googleMeet = "Google Meet"
    case zoom = "Zoom"
    case teams = "Microsoft Teams"
    case webex = "Webex"
    case facetime = "FaceTime"
    case chime = "Amazon Chime"
    case jitsi = "Jitsi Meet"
    case goToMeeting = "GoTo Meeting"
    case blueJeans = "BlueJeans"
    case whereby = "Whereby"
    case other = "Video Meeting"

    var icon: String {
        switch self {
        case .googleMeet: return "video.fill"
        case .zoom: return "video.badge.checkmark"
        case .teams: return "person.2.wave.2.fill"
        case .webex: return "video.circle.fill"
        case .facetime: return "video.bubble.left.fill"
        case .chime, .jitsi, .goToMeeting, .blueJeans, .whereby, .other: return "video.fill"
        }
    }
}

struct ConferenceInfo: Identifiable, Hashable, Sendable {
    var id: String { joinURL.absoluteString.lowercased() }
    let platform: ConferencePlatform
    let joinURL: URL
    var meetingID: String?
    var passcode: String?
    var pin: String?
    var dialIn: String?
    var extraURL: URL?
    var extraURLLabel: String?
}

enum ConferenceDetector {
    /// Detects video conference links, meeting IDs, passcodes, PINs, and dial-in numbers from an email message.
    static func detect(message: MailMessage) -> [ConferenceInfo] {
        var combined = MIME.plainText(message.html)
        if let cal = message.calendarText, !cal.isEmpty {
            combined += "\n" + cal
        }
        return detect(in: combined, html: message.html)
    }

    /// Detects video conference links and access details from a calendar event.
    static func detect(event: CalEvent) -> [ConferenceInfo] {
        detect(location: event.location, notes: event.notes)
    }

    /// Detects video conference links and access details from location and notes fields.
    static func detect(location: String, notes: String) -> [ConferenceInfo] {
        let combined = [location, notes].filter { !$0.isEmpty }.joined(separator: "\n")
        return detect(in: combined, html: nil)
    }

    /// Scans plain text and optional HTML for conference join URLs and nearby meeting IDs, passcodes, PINs, and dial-in info.
    static func detect(in text: String, html: String?) -> [ConferenceInfo] {
        let rawURLs = extractCandidateURLs(text: text, html: html)
        guard !rawURLs.isEmpty else { return [] }

        var found: [ConferenceInfo] = []
        var keyToIndex: [String: Int] = [:]
        var dialInInfoURL: URL?

        for url in rawURLs {
            let host = (url.host ?? "").lowercased()
            let abs = url.absoluteString.lowercased()
            if abs.contains("tel.meet") || abs.contains("zoom.us/u/") || abs.contains("dialin.teams.microsoft.com") {
                if dialInInfoURL == nil { dialInInfoURL = url }
                continue
            }
            guard let platform = classify(url: url, host: host) else { continue }
            let details = extractDetails(from: text, platform: platform, url: url)
            let key = dedupeKey(for: url, platform: platform, details: details)

            if let existingIndex = keyToIndex[key] {
                mergeDuplicate(at: existingIndex, in: &found, newURL: url, platform: platform, details: details, dialInInfoURL: dialInInfoURL)
                continue
            }

            // Microsoft Teams invites routinely include both a short `/meet/<id>` link and a legacy `/l/meetup-join/...` link
            // for the same meeting; collapse them even if one lacks an explicit Meeting ID in the URL.
            if platform == .teams, let existingIndex = found.firstIndex(where: { existing in
                existing.platform == .teams && isSameTeamsMeeting(existing: existing, newURL: url, newDetails: details)
            }) {
                mergeDuplicate(at: existingIndex, in: &found, newURL: url, platform: platform, details: details, dialInInfoURL: dialInInfoURL)
                keyToIndex[key] = existingIndex
                continue
            }

            keyToIndex[key] = found.count
            found.append(ConferenceInfo(
                platform: platform,
                joinURL: url,
                meetingID: details.meetingID,
                passcode: details.passcode,
                pin: details.pin,
                dialIn: details.dialIn,
                extraURL: dialInInfoURL,
                extraURLLabel: dialInInfoURL != nil ? "More phone numbers" : nil
            ))
        }

        // Attach a dial-in link discovered after the join URL if the first meeting lacks one.
        if let dialURL = dialInInfoURL, !found.isEmpty, found[0].extraURL == nil {
            found[0].extraURL = dialURL
            found[0].extraURLLabel = "More phone numbers"
        }

        return found
    }

    private static func mergeDuplicate(
        at index: Int,
        in found: inout [ConferenceInfo],
        newURL: URL,
        platform: ConferencePlatform,
        details: ExtractedDetails,
        dialInInfoURL: URL?
    ) {
        var existing = found[index]
        let oldScore = urlPreferenceScore(for: existing.joinURL, platform: platform)
        let newScore = urlPreferenceScore(for: newURL, platform: platform)
        if newScore > oldScore || (newScore == oldScore && newURL.absoluteString.count < existing.joinURL.absoluteString.count) {
            existing = ConferenceInfo(
                platform: existing.platform,
                joinURL: newURL,
                meetingID: existing.meetingID ?? details.meetingID,
                passcode: existing.passcode ?? details.passcode,
                pin: existing.pin ?? details.pin,
                dialIn: existing.dialIn ?? details.dialIn,
                extraURL: existing.extraURL ?? dialInInfoURL,
                extraURLLabel: existing.extraURLLabel ?? (dialInInfoURL != nil ? "More phone numbers" : nil)
            )
        } else {
            if existing.meetingID == nil { existing.meetingID = details.meetingID }
            if existing.passcode == nil { existing.passcode = details.passcode }
            if existing.pin == nil { existing.pin = details.pin }
            if existing.dialIn == nil { existing.dialIn = details.dialIn }
            if existing.extraURL == nil, let dialInInfoURL {
                existing.extraURL = dialInInfoURL
                existing.extraURLLabel = "More phone numbers"
            }
        }
        found[index] = existing
    }

    private static func isSameTeamsMeeting(existing: ConferenceInfo, newURL: URL, newDetails: ExtractedDetails) -> Bool {
        let oldPath = existing.joinURL.path.lowercased()
        let newPath = newURL.path.lowercased()
        let oldIsMeet = oldPath.contains("/meet/")
        let newIsMeet = newPath.contains("/meet/")
        let oldIsLegacy = oldPath.contains("/meetup-join")
        let newIsLegacy = newPath.contains("/meetup-join")

        // One is `/meet/<id>` and the other is `/l/meetup-join/...`: treat as the same meeting unless they have conflicting IDs.
        if (oldIsMeet && newIsLegacy) || (oldIsLegacy && newIsMeet) {
            let oldDigits = digitsOnly(existing.meetingID)
            let newDigits = digitsOnly(newDetails.meetingID)
            return oldDigits.isEmpty || newDigits.isEmpty || oldDigits == newDigits
        }
        return false
    }

    private static func dedupeKey(for url: URL, platform: ConferencePlatform, details: ExtractedDetails) -> String {
        switch platform {
        case .googleMeet:
            let code = url.pathComponents.last(where: { $0 != "/" && !$0.isEmpty })?.lowercased() ?? normalizedKey(for: url)
            return "meet:\(code)"
        case .zoom:
            if let digits = zoomDigits(from: url) ?? nonEmptyDigits(details.meetingID) {
                return "zoom:\(digits)"
            }
            return "zoom:\(normalizedKey(for: url))"
        case .teams:
            if let digits = teamsMeetDigits(from: url) ?? nonEmptyDigits(details.meetingID) {
                return "teams:\(digits)"
            }
            return "teams:\(normalizedKey(for: url))"
        default:
            if let digits = nonEmptyDigits(details.meetingID) {
                return "\(platform.rawValue):\(digits)"
            }
            return "\(platform.rawValue):\(normalizedKey(for: url))"
        }
    }

    private static func urlPreferenceScore(for url: URL, platform: ConferencePlatform) -> Int {
        let path = url.path.lowercased()
        let query = (url.query ?? "").lowercased()
        switch platform {
        case .teams:
            var score = 0
            if path.contains("/meet/") { score += 20 }
            else if path.contains("/meetup-join") { score += 5 }
            if query.contains("p=") { score += 10 }
            return score
        case .zoom:
            var score = 0
            if query.contains("pwd=") { score += 20 }
            if path.contains("/j/") || path.contains("/w/") { score += 10 }
            else if path.contains("/wc/join/") { score += 5 }
            return score
        case .googleMeet:
            return query.isEmpty ? 10 : 5
        default:
            return 0
        }
    }

    private static func zoomDigits(from url: URL) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"/(?:j|w|s|wc/join)/(\d{9,12})"#) else { return nil }
        let abs = url.absoluteString
        let ns = abs as NSString
        guard let m = regex.firstMatch(in: abs, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private static func teamsMeetDigits(from url: URL) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"/meet/(\d{9,20})"#) else { return nil }
        let abs = url.absoluteString
        let ns = abs as NSString
        guard let m = regex.firstMatch(in: abs, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return ns.substring(with: m.range(at: 1))
    }

    private static func digitsOnly(_ s: String?) -> String {
        (s ?? "").filter(\.isNumber)
    }

    private static func nonEmptyDigits(_ s: String?) -> String? {
        let d = digitsOnly(s)
        return d.count >= 6 ? d : nil
    }

    private static func classify(url: URL, host: String) -> ConferencePlatform? {
        let path = url.path.lowercased()
        let abs = url.absoluteString.lowercased()
        if host == "meet.google.com" && path.count > 3 && !path.hasPrefix("/landing") && !path.hasPrefix("/about") {
            return .googleMeet
        }
        if (host == "zoom.us" || host.hasSuffix(".zoom.us") || host == "zoom.com" || host.hasSuffix(".zoom.com"))
            && (path.contains("/j/") || path.contains("/w/") || path.contains("/my/") || path.contains("/s/") || path.contains("/wc/join/")) {
            return .zoom
        }
        if (host == "teams.microsoft.com" || host == "teams.live.com")
            && (path.contains("/meetup-join/") || path.contains("/meet/") || path.contains("/l/meetup-join")) {
            return .teams
        }
        if host.hasSuffix(".webex.com") && (path.contains("/meet/") || path.contains("/join/") || path.contains("/j.php") || path.contains("/wbxmjs/") || abs.contains("mtid=")) {
            return .webex
        }
        if host == "facetime.apple.com" && path.contains("/join") {
            return .facetime
        }
        if host == "chime.aws" && path.count > 2 {
            return .chime
        }
        if host == "meet.jit.si" && path.count > 2 {
            return .jitsi
        }
        if (host == "gotomeet.me" || host == "global.gotomeeting.com" || host == "app.gotomeeting.com" || host == "meet.goto.com") && path.count > 2 {
            return .goToMeeting
        }
        if (host == "bluejeans.com" || host.hasSuffix(".bluejeans.com")) && path.count > 2 {
            return .blueJeans
        }
        if host == "whereby.com" && path.count > 2 {
            return .whereby
        }
        return nil
    }

    private static func normalizedKey(for url: URL) -> String {
        var comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        comps?.fragment = nil
        return (comps?.string ?? url.absoluteString).lowercased()
    }

    private static func extractCandidateURLs(text: String, html: String?) -> [URL] {
        var out: [URL] = []
        var seen: Set<String> = []

        func add(_ raw: String) {
            var cleaned = MIME.decodeEntities(raw)
                .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>()[]\"'.,;")))
            if cleaned.hasSuffix(".") || cleaned.hasSuffix(",") || cleaned.hasSuffix(")") {
                cleaned = String(cleaned.dropLast())
            }
            guard let url = URL(string: cleaned),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else { return }
            if seen.insert(url.absoluteString).inserted {
                out.append(url)
            }
        }

        // 1. Extract href="..." links from HTML (catches buttons/hyperlinks where visible text isn't the URL).
        if let html, !html.isEmpty,
           let hrefRegex = try? NSRegularExpression(pattern: #"(?i)href\s*=\s*["'](https?://[^"'\s>]+)["']"#) {
            let ns = html as NSString
            for m in hrefRegex.matches(in: html, range: NSRange(location: 0, length: min(ns.length, 60_000))) {
                add(ns.substring(with: m.range(at: 1)))
            }
        }

        // 2. Extract raw URLs from plain text.
        if let urlRegex = try? NSRegularExpression(pattern: #"https?://[^\s<>\"'\)\]]+"#) {
            let ns = text as NSString
            for m in urlRegex.matches(in: text, range: NSRange(location: 0, length: min(ns.length, 40_000))) {
                add(ns.substring(with: m.range))
            }
        }

        return out
    }

    private struct ExtractedDetails {
        var meetingID: String?
        var passcode: String?
        var pin: String?
        var dialIn: String?
    }

    private static func extractDetails(from text: String, platform: ConferencePlatform, url: URL) -> ExtractedDetails {
        var d = ExtractedDetails()

        // Meeting ID from Zoom URL path (/j/1234567890) if not explicitly written in text
        if platform == .zoom, let digits = zoomDigits(from: url) {
            d.meetingID = formatMeetingID(digits)
        }

        // Explicit Meeting ID / Webinar ID / Conference ID in text (excluding "Phone conference ID")
        if let id = firstCapture(
            in: text,
            pattern: #"(?im)(?:meeting\s*id|webinar\s*id|(?<!phone\s)conference\s*id|meeting\s*number|access\s*code)\s*[:#]?\s*([0-9][0-9 \-]{6,22}[0-9])"#
        ) {
            d.meetingID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Passcode / Password in text
        if let pw = firstCapture(
            in: text,
            pattern: #"(?im)(?:passcode|password|meeting\s*passcode|meeting\s*password)\s*[:#]?\s*([A-Za-z0-9@#\$%\-_.*]{3,32})"#
        ) {
            d.passcode = pw.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // PIN or Teams Phone Conference ID
        if let pin = firstCapture(
            in: text,
            pattern: #"(?im)(?:\bPIN|phone\s+conference\s+id)\s*[:#]?\s*([0-9][0-9 \-]{2,15}#?)"#
        ) {
            d.pin = pin.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // Dial-in phone number (require a real phone format and skip "Phone conference ID")
        if let phone = firstCapture(
            in: text,
            pattern: #"(?im)(?:dial(?:\s+in|\s+by\s+phone|\s+by\s+your\s+location)?|dial-in|phone(?!\s+conference\s+id)|call\s+in|one\s+tap\s+mobile|or\s+dial|tel:)\b[^\n]{0,60}?(\+\d[\d\-\(\) \.]{7,18}\d(?:,,[0-9#*]+)?|\(?\d{3}\)?[\- \.]\d{3}[\- \.]\d{4}(?:,,[0-9#*]+)?)"#
        ) {
            let trimmed = phone.trimmingCharacters(in: .whitespacesAndNewlines)
            let phoneDigits = digitsOnly(trimmed)
            let idDigits = digitsOnly(d.meetingID)
            let pinDigits = digitsOnly(d.pin)
            if phoneDigits.count >= 8, phoneDigits != idDigits, phoneDigits != pinDigits {
                d.dialIn = trimmed
            }
        }

        return d
    }

    private static func firstCapture(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: min(ns.length, 30_000))),
              m.numberOfRanges > 1 else { return nil }
        let r = m.range(at: 1)
        guard r.location != NSNotFound else { return nil }
        let val = ns.substring(with: r).trimmingCharacters(in: .whitespacesAndNewlines)
        return val.isEmpty ? nil : val
    }

    private static func formatMeetingID(_ digits: String) -> String {
        let clean = digits.filter(\.isNumber)
        if clean.count == 11 {
            return "\(clean.prefix(3)) \(clean.dropFirst(3).prefix(4)) \(clean.suffix(4))"
        } else if clean.count == 10 {
            return "\(clean.prefix(3)) \(clean.dropFirst(3).prefix(3)) \(clean.suffix(4))"
        } else if clean.count == 9 {
            return "\(clean.prefix(3)) \(clean.dropFirst(3).prefix(3)) \(clean.suffix(3))"
        }
        return digits
    }
}
