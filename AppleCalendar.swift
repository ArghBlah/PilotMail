import Foundation
import EventKit
import AppKit

/// One calendar from Apple's Calendar app.
struct AppleCalendarInfo: Identifiable, Hashable {
    let id: String
    let title: String
    let colorHex: String
    let source: String      // e.g. "iCloud", "Exchange", "Google"
    let editable: Bool
}

/// Reads and edits events in the calendars set up in Apple's Calendar app (System Settings → Internet Accounts).
@MainActor
enum AppleCalendar {
    static let store = EKEventStore()
    nonisolated static let accountKey = "apple"   // used where a Google account email would go

    /// Asks for permission the first time. Returns true if we can read calendars.
    static func requestAccess() async -> Bool {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return true
        case .notDetermined:
            return (try? await store.requestFullAccessToEvents()) ?? false
        default: return false
        }
    }

    static var statusText: String {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return "Connected"
        case .notDetermined: return "Not connected yet"
        case .denied, .restricted: return "Access is off. Turn it on in System Settings → Privacy & Security → Calendars."
        case .writeOnly: return "Pilot Mail can only add events. Allow full access in System Settings → Privacy & Security → Calendars."
        @unknown default: return "Unknown"
        }
    }

    static func calendars() -> [AppleCalendarInfo] {
        store.calendars(for: .event).map { c in
            AppleCalendarInfo(id: c.calendarIdentifier, title: c.title, colorHex: (c.color ?? .systemBlue).hexString,
                              source: c.source?.title ?? "", editable: c.allowsContentModifications)
        }
        .sorted { ($0.source, $0.title) < ($1.source, $1.title) }
    }

    static func events(from: Date, to: Date, hidden: Set<String>) -> [CalEvent] {
        let cals = store.calendars(for: .event).filter { !hidden.contains("\(accountKey)|\($0.calendarIdentifier)") }
        guard !cals.isEmpty else { return [] }
        let predicate = store.predicateForEvents(withStart: from, end: to, calendars: cals)
        return store.events(matching: predicate).map { e in
            CalEvent(account: accountKey,
                     calendarID: e.calendar.calendarIdentifier,
                     calendarName: e.calendar.title,
                     calendarColor: (e.calendar.color ?? .systemBlue).hexString,
                     eventID: "\(e.eventIdentifier ?? e.calendarItemIdentifier)@\(Int(e.startDate.timeIntervalSince1970))",
                     title: e.title ?? "(no title)",
                     start: e.startDate, end: e.endDate, allDay: e.isAllDay,
                     location: e.location ?? "", notes: e.notes ?? "",
                     htmlLink: nil,
                     seriesID: e.hasRecurrenceRules ? (e.calendarItemIdentifier) : nil,
                     attendeeCount: (e.attendees ?? []).filter { !$0.isCurrentUser }.count)
        }
    }

    /// Finds the exact occurrence (repeating events share one identifier).
    private static func find(_ eventID: String) -> EKEvent? {
        let parts = eventID.split(separator: "@").map(String.init)
        guard parts.count == 2, let ts = Double(parts[1]) else { return store.event(withIdentifier: eventID) }
        let start = Date(timeIntervalSince1970: ts)
        let predicate = store.predicateForEvents(withStart: start.addingTimeInterval(-60), end: start.addingTimeInterval(60), calendars: nil)
        return store.events(matching: predicate).first { $0.eventIdentifier == parts[0] }
            ?? store.event(withIdentifier: parts[0])
    }

    static func save(calendarID: String, eventID: String?, title: String, start: Date, end: Date,
                     allDay: Bool, location: String, notes: String, rule: EventRepeat? = nil) throws {
        let e = eventID.flatMap(find) ?? EKEvent(eventStore: store)
        if let cal = store.calendar(withIdentifier: calendarID) { e.calendar = cal }
        e.title = title
        e.startDate = start
        e.endDate = allDay ? Calendar.current.date(bySettingHour: 23, minute: 59, second: 0, of: end) ?? end : end
        e.isAllDay = allDay
        e.location = location.isEmpty ? nil : location
        e.notes = notes.isEmpty ? nil : notes
        if let rule { e.recurrenceRules = [rule.ekRule(start: start)] }
        try store.save(e, span: rule != nil ? .futureEvents : .thisEvent, commit: true)
    }

    static func delete(eventID: String) throws {
        guard let e = find(eventID) else { return }
        try store.remove(e, span: .thisEvent, commit: true)
    }

    /// The first time, hide Apple calendars that come from Google, since Pilot Mail already shows those directly.
    static func hideGoogleDuplicatesOnce(_ hidden: inout Set<String>) {
        guard !UserDefaults.standard.bool(forKey: "appleDuplicatesHidden") else { return }
        for c in calendars() where c.source.lowercased().contains("google") || c.source.lowercased().contains("gmail") {
            hidden.insert("\(accountKey)|\(c.id)")
        }
        UserDefaults.standard.set(true, forKey: "appleDuplicatesHidden")
    }
}

extension NSColor {
    var hexString: String {
        let c = usingColorSpace(.sRGB) ?? .gray
        return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}
