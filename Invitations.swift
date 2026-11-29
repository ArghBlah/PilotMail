import SwiftUI
import EventKit

// MARK: - Calendar invitations and events from email (7.1)
//
// Invitations: an email with a calendar invite (an .ics part, from Google Calendar, Outlook, Apple Calendar,
// Zoom, Calendly…) shows a card above the message: what, when, where, who's organising, and Yes / Maybe / No.
// Beside it, the rest of your calendar that day, with anything that overlaps marked.
//
// How an answer is sent:
// - Gmail: Google Calendar has usually added the invitation already. Your answer is set there, and Google tells
//   the organiser (the same as answering in Google Calendar).
// - iCloud, or an invitation Google Calendar doesn't have: a standard reply email goes to the organiser (what
//   Apple Mail and Outlook send), and Yes or Maybe adds the event to your calendar (Google's for a Gmail
//   account, Apple Calendar for iCloud) unless it's there already.
// Cancellations show "Cancelled" and offer to remove the event; replies to your own invitations say who
// accepted or declined.
//
// Events from email: Make Event (in the buttons above an email, or right-click the sender) opens the event
// editor with the subject, the first date and address in the email, a note of who it's from, and (Google
// calendars) the option to invite the people on the email.

// MARK: The invitation

struct Invitation: Equatable, Sendable {
    enum Answer: String, Sendable { case accepted = "ACCEPTED", tentative = "TENTATIVE", declined = "DECLINED", unanswered = "NEEDS-ACTION"
        var google: String {
            switch self { case .accepted: "accepted"; case .tentative: "tentative"; case .declined: "declined"; case .unanswered: "needsAction" }
        }
        var word: String {
            switch self { case .accepted: "Accepted"; case .tentative: "Maybe"; case .declined: "Declined"; case .unanswered: "Not answered" }
        }
        init(google: String?) {
            switch google { case "accepted": self = .accepted; case "tentative": self = .tentative
            case "declined": self = .declined; default: self = .unanswered }
        }
    }
    struct Person: Equatable, Sendable { let email: String; let name: String; let answer: Answer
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

// MARK: Reading .ics

enum ICS {
    static func parse(_ text: String) -> Invitation? {
        // Long lines are folded: a line starting with a space or tab continues the one before.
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
                else if inEvent { depth += 1 }                       // an alarm inside the event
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

    /// "DTSTART;TZID=Europe/Paris:20261201T140000" → name, parameters, value.
    static func split(_ line: String) -> (String, [String: String], String) {
        // The value starts at the first colon that isn't inside quotes.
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

    /// Time zone names, including the Windows ones Outlook uses ("Pacific Standard Time").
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

    /// "PT1H30M", "P1D" → seconds.
    private static func parseDuration(_ s: String) -> TimeInterval? {
        var total: TimeInterval = 0, num = ""
        for c in s.uppercased() {
            if c.isNumber { num.append(c); continue }
            let n = Double(num) ?? 0
            switch c { case "W": total += n * 604800; case "D": total += n * 86400; case "H": total += n * 3600
            case "M": total += n * 60; case "S": total += n; default: break }
            num = ""
        }
        return total > 0 ? total : nil
    }

    /// Folds a line at 73 characters, as calendar files expect.
    static func fold(_ line: String) -> String {
        var out: [String] = [], rest = Substring(line)
        while rest.count > 73 { out.append(String(rest.prefix(73))); rest = rest.dropFirst(73) }
        out.append(String(rest))
        return out.joined(separator: "\r\n ")
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,").replacingOccurrences(of: "\n", with: "\\n")
    }
}

extension MailMessage {
    /// Whether this email might carry an invitation (worth looking for one).
    var mayBeInvitation: Bool {
        calendarText != nil || calendarPart != nil
            || attachments.contains { $0.mimeType.hasPrefix("text/calendar") || $0.filename.lowercased().hasSuffix(".ics") }
    }
}

// MARK: Answering

@MainActor
enum InviteResponder {
    private static let answersKey = "inviteAnswers"

    /// Answers given in Pilot Mail, by invitation ("uid" → ACCEPTED/TENTATIVE/DECLINED).
    static func saved(_ uid: String) -> Invitation.Answer? {
        (UserDefaults.standard.dictionary(forKey: answersKey)?[uid] as? String).flatMap(Invitation.Answer.init(rawValue:))
    }

    private static func remember(_ a: Invitation.Answer, _ uid: String) {
        var d = UserDefaults.standard.dictionary(forKey: answersKey) ?? [:]
        d[uid] = a.rawValue
        if d.count > 500 { d.removeValue(forKey: d.keys.first!) }
        UserDefaults.standard.set(d, forKey: answersKey)
    }

    /// The invitation's text, from the email or its .ics attachment.
    static func text(of m: MailMessage, model: AppModel) async -> String? {
        if let t = m.calendarText { return t }
        let part = m.calendarPart ?? (
            m.attachments.first { $0.mimeType.hasPrefix("text/calendar") || $0.filename.lowercased().hasSuffix(".ics") })
        guard let part, let data = await model.downloadAttachment(part, account: m.account) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    /// The event in Google Calendar, if Google added it (Gmail accounts).
    static func googleEvent(_ inv: Invitation, account: String, model: AppModel) async -> GoogleInvite? {
        guard let c = model.clients[account] else { return nil }
        let url = "https://www.googleapis.com/calendar/v3/calendars/primary/events"
        guard let list = try? await c.get(GoogleInviteList.self, url, query: [("iCalUID", inv.uid), ("showDeleted", "false")])
        else { return nil }
        return list.items?.first { $0.status != "cancelled" }
    }

    /// Sends your answer. Returns a sentence saying what happened.
    static func answer(_ a: Invitation.Answer, to inv: Invitation, in m: MailMessage, model: AppModel) async throws -> String {
        let account = m.account
        let who = inv.organizer?.label ?? "the organiser"
        if let ev = await googleEvent(inv, account: account, model: model), let c = model.clients[account] {
            var guests = ev.attendees ?? []
            if let i = guests.firstIndex(where: { $0.isSelf == true || $0.email?.lowercased() == account.lowercased() }) {
                guests[i].responseStatus = a.google
            } else {
                guests.append(GoogleGuest(email: account, responseStatus: a.google))
            }
            let url = "https://www.googleapis.com/calendar/v3/calendars/primary/events/\(ev.id)?sendUpdates=all"
            _ = try await c.send("PATCH", url, body: GuestPatch(attendees: guests), returning: GoogleInvite.self)
            remember(a, inv.uid)
            await model.refresh(quiet: true)
            return "\(a.word). Your Google Calendar is updated and \(who) has been told."
        }

        // A reply email to the organiser.
        guard let organizer = inv.organizer?.email, let svc = model.mail(account) else {
            throw MailError.server("This invitation doesn't say who to reply to.")
        }
        try await svc.send(raw: replyEmail(a, inv: inv, from: account, to: organizer), threadID: nil)
        remember(a, inv.uid)

        var added = ""
        if a != .declined, !inv.isCancellation, !alreadyInCalendar(inv, model: model) {
            if model.clients[account] != nil {
                if await model.saveEvent(account: account, calendarID: account, eventID: nil, title: inv.title,
                                      start: inv.start, end: shownEnd(inv), allDay: inv.allDay,
                                      location: inv.location, notes: inv.notes) {
                    added = " It's in your Google Calendar."
                }
            } else if await AppleCalendar.requestAccess(),
                      let cal = AppleCalendar.store.defaultCalendarForNewEvents {
                if await model.saveEvent(account: AppleCalendar.accountKey, calendarID: cal.calendarIdentifier, eventID: nil,
                                      title: inv.title, start: inv.start, end: shownEnd(inv), allDay: inv.allDay,
                                      location: inv.location, notes: inv.notes) {
                    added = " It's in Apple Calendar (\(cal.title))."
                }
            }
        }
        return "\(a.word). A reply went to \(who).\(added)"
    }

    /// All-day ends in invitations are the day after; the event editor wants the last day.
    private static func shownEnd(_ inv: Invitation) -> Date {
        inv.allDay ? Calendar.current.date(byAdding: .day, value: -1, to: inv.end) ?? inv.end : inv.end
    }

    static func alreadyInCalendar(_ inv: Invitation, model: AppModel) -> Bool {
        model.events.contains { abs($0.start.timeIntervalSince(inv.start)) < 60 && $0.title == inv.title }
    }

    /// The standard reply (iTIP), as Apple Mail and Outlook send it.
    private static func replyEmail(_ a: Invitation.Answer, inv: Invitation, from me: String, to organizer: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        // (8.3) Nothing from the invitation can add its own lines to the reply: line breaks removed,
        // and no quotes inside the name.
        func oneLine(_ s: String) -> String {
            // Folded lines (a line break then a space) are joined first, as calendars expect.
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

// Google Calendar shapes for answering.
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
    init(email: String, responseStatus: String) { self.email = email; self.responseStatus = responseStatus }
}
struct GoogleInvite: Decodable, Sendable { let id: String; let status: String?; let attendees: [GoogleGuest]? }
private struct GoogleInviteList: Decodable, Sendable { let items: [GoogleInvite]? }
private struct GuestPatch: Encodable, Sendable { let attendees: [GoogleGuest] }

// MARK: The card

struct InvitationCard: View {
    @Environment(AppModel.self) private var model
    let message: MailMessage
    @State private var inv: Invitation?
    @State private var answer: Invitation.Answer?
    @State private var inGoogle = false
    @State private var busy = false
    @State private var result: String?
    @State private var problem: String?

    var body: some View {
        Group {
            if let inv { card(inv) }
        }
        .task(id: message.id) { await load() }
    }

    private func load() async {
        guard let text = await InviteResponder.text(of: message, model: model), let i = ICS.parse(text) else { return }
        inv = i
        answer = InviteResponder.saved(i.uid) ?? i.me(message.account).map(\.answer).flatMap { $0 == .unanswered ? nil : $0 }
        if !i.isReply, !i.isCancellation, let ev = await InviteResponder.googleEvent(i, account: message.account, model: model) {
            inGoogle = true
            let mine = ev.attendees?.first { $0.isSelf == true || $0.email?.lowercased() == message.account.lowercased() }
            let a = Invitation.Answer(google: mine?.responseStatus)
            if a != .unanswered { answer = a }
        }
    }

    @ViewBuilder private func card(_ inv: Invitation) -> some View {
        let past = inv.end < Date()
        HStack(alignment: .top, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Label(inv.isCancellation ? "Cancelled" : inv.isReply ? "Reply to your invitation" : "Invitation",
                      systemImage: inv.isCancellation ? "calendar.badge.minus" : "calendar.badge.plus")
                    .font(.caption.weight(.semibold)).foregroundStyle(inv.isCancellation ? Color.red : Color.accentColor)
                Text(inv.title).font(.headline).strikethrough(inv.isCancellation)
                Text(inv.whenText + (inv.repeats ? " · repeats" : "")).font(.callout)
                if !inv.location.isEmpty {
                    Label(inv.location, systemImage: "mappin").font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                if let o = inv.organizer, !inv.isReply {
                    Text(inv.organizedBy(message.account) ? "You're organising this" : "From \(o.label)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if inv.isReply {
                    ForEach(inv.attendees.filter { $0.answer != .unanswered }, id: \.email) { p in
                        Text("\(p.label): \(p.answer.word)").font(.callout)
                    }
                } else if !inv.attendees.isEmpty {
                    Text("\(inv.attendees.count) \(inv.attendees.count == 1 ? "person" : "people") invited")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if inv.isCancellation {
                    if let e = matching(inv) {
                        Button("Remove from My Calendar") { Task { await model.deleteEvent(e) } }.controlSize(.small)
                    }
                } else if !inv.isReply && !inv.organizedBy(message.account) {
                    if past {
                        Text("This has already happened.").font(.caption).foregroundStyle(.secondary)
                    } else {
                        answerButtons(inv)
                    }
                }
                if let result { Text(result).font(.caption).foregroundStyle(.secondary) }
                if let problem { Text(problem).font(.caption).foregroundStyle(.red) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !inv.isReply {
                Divider()
                dayBeside(inv).frame(width: 210, alignment: .leading)
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor.opacity(0.25)))
    }

    private func answerButtons(_ inv: Invitation) -> some View {
        HStack(spacing: 6) {
            ForEach([Invitation.Answer.accepted, .tentative, .declined], id: \.rawValue) { a in
                let chosen = answer == a
                Button { Task { await send(a, inv) } } label: {
                    Label(a == .accepted ? "Yes" : a == .tentative ? "Maybe" : "No",
                          systemImage: chosen ? "checkmark.circle.fill" : a == .accepted ? "checkmark" : a == .tentative ? "questionmark" : "xmark")
                }
                .buttonStyle(.bordered)
                .tint(chosen ? (a == .declined ? Color.red : a == .tentative ? Color.orange : Color.green) : nil)
                .disabled(busy)
            }
            if busy { ProgressView().controlSize(.small) }
        }
        .controlSize(.small)
        .pilotTip(inGoogle ? "Your answer is saved in Google Calendar and the organiser is told."
                           : "A reply goes to the organiser, and Yes or Maybe puts it in your calendar.")
    }

    private func send(_ a: Invitation.Answer, _ inv: Invitation) async {
        busy = true; problem = nil
        defer { busy = false }
        do {
            result = try await InviteResponder.answer(a, to: inv, in: message, model: model)
            answer = a
        } catch {
            problem = "Couldn't send your answer: \(error.localizedDescription)"
        }
    }

    /// The rest of that day in your calendars, overlaps in orange.
    private func dayBeside(_ inv: Invitation) -> some View {
        let cal = Calendar.current
        let day = inv.start
        let others = model.events
            .filter { cal.isDate($0.start, inSameDayAs: day) || ($0.allDay && $0.start <= day && $0.end > day) }
            .filter { !(abs($0.start.timeIntervalSince(inv.start)) < 60 && $0.title == inv.title) }
            .sorted { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) }
        return VStack(alignment: .leading, spacing: 4) {
            Text(day.formatted(.dateTime.weekday(.wide).month().day())).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if others.isEmpty {
                Text("Nothing else that day.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(others.prefix(8)) { e in
                let clash = !inv.allDay && !e.allDay && e.start < inv.end && e.end > inv.start
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Circle().fill(Color(hex: e.calendarColor)).frame(width: 6, height: 6)
                    Text(e.allDay ? "All day" : e.start.formatted(date: .omitted, time: .shortened))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Text(e.title).font(.caption).lineLimit(1)
                }
                .foregroundStyle(clash ? Color.orange : Color.primary)
                .help(clash ? "Overlaps with this invitation" : "")
            }
            if others.contains(where: { !inv.allDay && !$0.allDay && $0.start < inv.end && $0.end > inv.start }) {
                Label("Overlaps", systemImage: "exclamationmark.triangle.fill").font(.caption2).foregroundStyle(.orange)
            }
        }
    }

    private func matching(_ inv: Invitation) -> CalEvent? {
        model.events.first { abs($0.start.timeIntervalSince(inv.start)) < 60 && $0.title == inv.title }
    }
}

// MARK: - Events from email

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

        // The first date in the email that's today or later, and the first street address.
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

        // The people on the email.
        let me = m.account.lowercased()
        var guests: [String] = [], names: [String] = []
        for field in [m.from, m.to, m.cc] {
            for one in MIME.splitAddressList(field) {      // (8.3)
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

extension AppModel {
    /// (7.1) A new Google Calendar event with guests, who get an invitation from Google.
    func createEventWithGuests(account: String, calendarID: String, title: String, start: Date, end: Date, allDay: Bool,
                               location: String, notes: String, guests: [String], rule: EventRepeat?) async {
        guard let c = clients[account] else { return }
        let b = CalendarAPI.body(title: title, start: start, end: end, allDay: allDay, location: location, notes: notes)
        let body = GuestEventBody(summary: b.summary, description: b.description, location: b.location, start: b.start, end: b.end,
                                  recurrence: rule.map { [$0.rrule(start: start, allDay: allDay)] },
                                  attendees: guests.map { GoogleGuest(email: $0, responseStatus: "needsAction") })
        let enc = calendarID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "@#/"))) ?? calendarID
        do {
            _ = try await c.send("POST", "https://www.googleapis.com/calendar/v3/calendars/\(enc)/events?sendUpdates=all",
                                 body: body, returning: GoogleInvite.self)
            await refresh(quiet: true)
        } catch { errorMessage = "Couldn't create the event: \(error.localizedDescription)" }
    }
}

private struct GuestEventBody: Encodable, Sendable {
    let summary: String
    let description: String
    let location: String
    let start: GTime
    let end: GTime
    let recurrence: [String]?
    let attendees: [GoogleGuest]
}
