import Foundation

/// A calendar event as shown in the list.
struct CalEvent: Identifiable, Hashable, Sendable, Codable {
    var id: String { "\(account)|\(calendarID)|\(eventID)" }
    let account: String
    let calendarID: String
    let calendarName: String
    let calendarColor: String
    let eventID: String
    var title: String
    var start: Date
    var end: Date
    var allDay: Bool
    var location: String
    var notes: String
    let htmlLink: String?
    var seriesID: String? = nil     // set when it's one of a repeating series (same for every occurrence)
    var attendeeCount = 0           // other people invited (0 = just you)

    /// Identifies the whole repeating series, across every occurrence.
    var seriesKey: String? { seriesID.map { "\(account)|\(calendarID)|\($0)" } }
}

// MARK: - Calendar JSON shapes

private struct CalList: Decodable, Sendable { let items: [CalListEntry]? }
struct CalListEntry: Decodable, Sendable, Hashable {
    let id: String
    let summary: String?
    let summaryOverride: String?
    let backgroundColor: String?
    let accessRole: String?
    let selected: Bool?
    var name: String { summaryOverride ?? summary ?? id }
    var canEdit: Bool { accessRole == "owner" || accessRole == "writer" }
}
private struct EventList: Decodable, Sendable { let items: [GEvent]?; let nextPageToken: String? }
private struct GEvent: Decodable, Sendable {
    let id: String
    let status: String?
    let summary: String?
    let description: String?
    let location: String?
    let htmlLink: String?
    let start: GTime?
    let end: GTime?
    let recurringEventId: String?
    let attendees: [GAttendee]?
}
private struct GAttendee: Decodable, Sendable { let `self`: Bool?; let resource: Bool? }
struct GTime: Codable, Sendable {
    var date: String?       // all-day: "2026-11-21"
    var dateTime: String?   // timed: RFC 3339
    var timeZone: String?
}
struct EventBody: Encodable, Sendable {
    let summary: String
    let description: String
    let location: String
    let start: GTime
    let end: GTime
    var recurrence: [String]? = nil   // RRULE lines, for repeating events (left out when nil)
}
private struct Created: Decodable, Sendable { let id: String }

struct CalendarAPI {
    let client: GoogleClient
    private let base = "https://www.googleapis.com/calendar/v3"

    func calendars() async throws -> [CalListEntry] {
        try await client.get(CalList.self, "\(base)/users/me/calendarList").items ?? []
    }

    func events(in cal: CalListEntry, from: Date, to: Date) async throws -> [CalEvent] {
        let iso = ISO8601DateFormatter()
        var items: [GEvent] = []
        var pageToken: String?
        // Follow pages so long ranges (up to 12 months) come back complete.
        repeat {
            var q: [(String, String)] = [
                ("timeMin", iso.string(from: from)), ("timeMax", iso.string(from: to)),
                ("singleEvents", "true"), ("orderBy", "startTime"), ("maxResults", "250")
            ]
            if let pageToken { q.append(("pageToken", pageToken)) }
            let list = try await client.get(EventList.self, "\(base)/calendars/\(Self.enc(cal.id))/events", query: q)
            items += list.items ?? []
            pageToken = list.nextPageToken
        } while pageToken != nil && items.count < 2000
        return items.compactMap { e in
            guard e.status != "cancelled", let s = e.start, let en = e.end,
                  let start = Self.parse(s), let end = Self.parse(en) else { return nil }
            return CalEvent(account: client.email, calendarID: cal.id, calendarName: cal.name,
                            calendarColor: cal.backgroundColor ?? "#2E86AB", eventID: e.id,
                            title: e.summary ?? "(no title)", start: start, end: end,
                            allDay: s.date != nil, location: e.location ?? "",
                            notes: e.description ?? "", htmlLink: e.htmlLink,
                            seriesID: e.recurringEventId,
                            attendeeCount: (e.attendees ?? []).filter { $0.`self` != true && $0.resource != true }.count)
        }
    }

    func create(calendarID: String, _ body: EventBody) async throws {
        _ = try await client.send("POST", "\(base)/calendars/\(Self.enc(calendarID))/events", body: body, returning: Created.self)
    }

    func update(calendarID: String, eventID: String, _ body: EventBody) async throws {
        _ = try await client.send("PATCH", "\(base)/calendars/\(Self.enc(calendarID))/events/\(eventID)", body: body, returning: Created.self)
    }

    func delete(calendarID: String, eventID: String) async throws {
        _ = try await client.request("DELETE", "\(base)/calendars/\(Self.enc(calendarID))/events/\(eventID)")
    }

    // MARK: helpers
    static func body(title: String, start: Date, end: Date, allDay: Bool, location: String, notes: String) -> EventBody {
        let tz = TimeZone.current.identifier
        if allDay {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.timeZone = .current
            // Google's all-day end date is exclusive, so add a day.
            let endDay = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: end))!
            return EventBody(summary: title, description: notes, location: location,
                             start: GTime(date: f.string(from: start)), end: GTime(date: f.string(from: endDay)))
        }
        let iso = ISO8601DateFormatter()
        return EventBody(summary: title, description: notes, location: location,
                         start: GTime(dateTime: iso.string(from: start), timeZone: tz),
                         end: GTime(dateTime: iso.string(from: end), timeZone: tz))
    }

    // Date formatters are slow to create, and a few months of calendars can mean thousands of dates,
    // so these are made once and reused.
    private static let isoPlain = ISO8601DateFormatter()
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let dayFormat: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        f.timeZone = .autoupdatingCurrent
        return f
    }()

    static func parse(_ t: GTime) -> Date? {
        if let d = t.dateTime { return isoPlain.date(from: d) ?? isoFractional.date(from: d) }
        if let d = t.date { return dayFormat.date(from: d) }
        return nil
    }

    static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "@#/"))) ?? s
    }
}
