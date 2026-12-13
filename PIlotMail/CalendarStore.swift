import Foundation
import SwiftUI

/// Dedicated observable service managing Google & Apple Calendar events, calendars, visibility, and completion ticks.
@MainActor
@Observable
final class CalendarStore {
    var events: [CalEvent] = [] { didSet { eventsVersion &+= 1 } }
    /// Goes up whenever `events` changes, so derived views and helpers know when to recompute.
    @ObservationIgnored private(set) var eventsVersion = 0
    var calendars: [String: [CalListEntry]] = [:]
    var hiddenCalendars: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "hiddenCalendars") ?? []) {
        didSet { UserDefaults.standard.set(Array(hiddenCalendars), forKey: "hiddenCalendars") }
    }
    var cascadeMonths: Int = max(1, UserDefaults.standard.integer(forKey: "cascadeMonths") == 0 ? 3 : UserDefaults.standard.integer(forKey: "cascadeMonths")) {
        didSet { UserDefaults.standard.set(cascadeMonths, forKey: "cascadeMonths") }
    }
    /// Calendar events you've ticked off (kept on this Mac).
    var completedEvents: [String: CompletedEvent] = {
        guard let data = UserDefaults.standard.data(forKey: "completedEvents"),
              let list = try? JSONDecoder().decode([CompletedEvent].self, from: data) else { return [:] }
        return Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(Array(completedEvents.values)) {
                UserDefaults.standard.set(data, forKey: "completedEvents")
            }
        }
    }
    /// Show events from the calendars set up in Apple's Calendar app (iCloud, Exchange, etc.).
    var useAppleCalendar = UserDefaults.standard.bool(forKey: "useAppleCalendar") {
        didSet { UserDefaults.standard.set(useAppleCalendar, forKey: "useAppleCalendar") }
    }
    var appleCalendars: [AppleCalendarInfo] = []
    var appleCalendarStatus = ""

    /// From the start of last month (so the month view can show recent weeks) to a few months ahead.
    var eventRange: (from: Date, to: Date) {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let thisMonth = cal.date(from: cal.dateComponents([.year, .month], from: today)) ?? today
        let from = cal.date(byAdding: .month, value: -1, to: thisMonth) ?? today
        let to = cal.date(byAdding: .month, value: max(cascadeMonths, 3), to: today) ?? today.addingTimeInterval(90 * 86400)
        return (from, to)
    }

    func removeAccount(_ email: String) {
        events.removeAll { $0.account == email }
        calendars[email] = nil
    }

    /// Google calendars (every account and every calendar at once), plus Apple Calendar.
    func loadCalendars(accounts: [Account], clients: [String: GoogleClient], from: Date, to: Date) async -> [String] {
        struct Loaded: Sendable {
            let email: String; let cals: [CalListEntry]; let events: [CalEvent]
            let failed: [String]
            let problems: [String]
            let reached: Bool
        }
        struct OneCalendar: Sendable { let entry: CalListEntry; let events: [CalEvent]?; let problem: String? }
        let hidden = hiddenCalendars
        let google = accounts.compactMap { a in clients[a.email].map { (a.email, $0) } }
        let results: [Loaded] = await allAtOnce(google) { job in
            let (email, client) = job
            let api = CalendarAPI(client: client)
            let loaded: Loaded
            do {
                let cals = try await api.calendars()
                let shown = cals.filter { !hidden.contains("\(email)|\($0.id)") }
                let lists: [OneCalendar] = await allAtOnce(shown) { entry in
                    let one: OneCalendar
                    do { one = OneCalendar(entry: entry, events: try await api.events(in: entry, from: from, to: to), problem: nil) }
                    catch { one = OneCalendar(entry: entry, events: nil, problem: error.localizedDescription) }
                    return one
                }
                let bad = lists.filter { $0.events == nil }
                loaded = Loaded(email: email, cals: cals, events: lists.flatMap { $0.events ?? [] },
                                failed: bad.map { "\(email)|\($0.entry.id)" },
                                problems: bad.map { "\(email) calendar “\($0.entry.name)”: \($0.problem ?? "couldn't load")" },
                                reached: true)
            } catch {
                loaded = Loaded(email: email, cals: [], events: [], failed: [],
                                problems: ["\(email) calendar: \(error.localizedDescription)"], reached: false)
            }
            return loaded
        }
        var problems: [String] = []
        var fresh: [CalEvent] = []
        var unreachable = Set<String>()
        var failed = Set<String>()
        for r in results {
            problems += r.problems
            if r.reached { calendars[r.email] = r.cals; fresh += r.events; failed.formUnion(r.failed) }
            else { unreachable.insert(r.email) }
        }
        let kept = events.filter { unreachable.contains($0.account) || failed.contains("\($0.account)|\($0.calendarID)") }
        let apple = await loadAppleEvents(from: from, to: to)
        events = (kept + fresh + apple).sorted { $0.start < $1.start }
        return problems
    }

    func loadAppleEvents(from: Date, to: Date) async -> [CalEvent] {
        guard useAppleCalendar else { appleCalendars = []; return [] }
        guard await AppleCalendar.requestAccess() else {
            appleCalendarStatus = AppleCalendar.statusText
            return []
        }
        appleCalendarStatus = AppleCalendar.statusText
        AppleCalendar.hideGoogleDuplicatesOnce(&hiddenCalendars)
        appleCalendars = AppleCalendar.calendars()
        return AppleCalendar.events(from: from, to: to, hidden: hiddenCalendars)
    }

    // MARK: - Editing

    func editableCalendars(accounts: [Account]) -> [AppModel.EditableCalendar] {
        let google = accounts.flatMap { a in
            (calendars[a.email] ?? []).filter(\.canEdit).map { AppModel.EditableCalendar(account: a.email, cal: $0) }
        }
        let apple = appleCalendars.filter(\.editable).map { c in
            AppModel.EditableCalendar(account: AppleCalendar.accountKey,
                                      cal: CalListEntry(id: c.id, summary: "\(c.title) (\(c.source))", summaryOverride: nil,
                                                        backgroundColor: c.colorHex, accessRole: "owner", selected: nil))
        }
        return google + apple
    }

    @discardableResult
    func saveEvent(account: String, calendarID: String, eventID: String?, title: String,
                   start: Date, end: Date, allDay: Bool, location: String, notes: String,
                   clients: [String: GoogleClient],
                   refresh: @escaping @MainActor () async -> Void,
                   onError: @escaping @MainActor (String) -> Void,
                   recordUndo: Bool = true) async -> Bool {
        let previous = (recordUndo && eventID != nil) ? events.first { $0.eventID == eventID && $0.account == account } : nil
        if account == AppleCalendar.accountKey {
            do {
                try AppleCalendar.save(calendarID: calendarID, eventID: eventID, title: title, start: start, end: end,
                                       allDay: allDay, location: location, notes: notes)
                await refresh()
                if let prev = previous {
                    UndoHistory.shared.record("Edited “\(title)”") { [weak self] in
                        await self?.saveEvent(account: prev.account, calendarID: prev.calendarID, eventID: prev.eventID,
                                              title: prev.title, start: prev.start, end: prev.end, allDay: prev.allDay,
                                              location: prev.location, notes: prev.notes,
                                              clients: clients, refresh: refresh, onError: onError, recordUndo: false) ?? false
                    }
                }
                return true
            } catch {
                onError("Apple Calendar: \(error.localizedDescription)")
                return false
            }
        }
        guard let c = clients[account] else {
            onError("Couldn't save the event: \(account) isn't signed in. Check Settings → Accounts.")
            return false
        }
        let body = CalendarAPI.body(title: title, start: start, end: end, allDay: allDay, location: location, notes: notes)
        do {
            if let eventID { try await CalendarAPI(client: c).update(calendarID: calendarID, eventID: eventID, body) }
            else { try await CalendarAPI(client: c).create(calendarID: calendarID, body) }
            await refresh()
            if let prev = previous {
                UndoHistory.shared.record("Edited “\(title)”") { [weak self] in
                    await self?.saveEvent(account: prev.account, calendarID: prev.calendarID, eventID: prev.eventID,
                                          title: prev.title, start: prev.start, end: prev.end, allDay: prev.allDay,
                                          location: prev.location, notes: prev.notes,
                                          clients: clients, refresh: refresh, onError: onError, recordUndo: false) ?? false
                }
            }
            return true
        } catch {
            onError("Couldn't save the event: \(error.localizedDescription)")
            return false
        }
    }

    func deleteEvent(_ ev: CalEvent,
                     clients: [String: GoogleClient],
                     refresh: @escaping @MainActor () async -> Void,
                     onError: @escaping @MainActor (String) -> Void,
                     recordUndo: Bool = true) async {
        do {
            if ev.account == AppleCalendar.accountKey {
                try AppleCalendar.delete(eventID: ev.eventID)
            } else {
                guard let c = clients[ev.account] else { return }
                try await CalendarAPI(client: c).delete(calendarID: ev.calendarID, eventID: ev.eventID)
            }
            events.removeAll { $0.id == ev.id }
            if recordUndo {
                UndoHistory.shared.record("Deleted “\(ev.title)”") { [weak self] in
                    await self?.saveEvent(account: ev.account, calendarID: ev.calendarID, eventID: nil,
                                          title: ev.title, start: ev.start, end: ev.end, allDay: ev.allDay,
                                          location: ev.location, notes: ev.notes,
                                          clients: clients, refresh: refresh, onError: onError, recordUndo: false) ?? false
                }
            }
        } catch { onError(error.localizedDescription) }
    }

    // MARK: - Ticking off calendar events

    func isCompleted(_ ev: CalEvent) -> Bool { completedEvents["e|\(ev.id)"] != nil }

    func toggleCompleted(_ ev: CalEvent) {
        let key = "e|\(ev.id)"
        if completedEvents[key] != nil { completedEvents[key] = nil }
        else {
            completedEvents[key] = CompletedEvent(key: key, title: ev.title, start: ev.start,
                                                  calendarName: ev.calendarName, completedAt: Date())
        }
    }

    var completedUnclearCount: Int {
        completedEvents.values.filter { $0.clearedAt == nil }.count
    }

    func clearCompleted(at now: Date) {
        var updated = completedEvents
        for (k, v) in updated where v.clearedAt == nil { updated[k]?.clearedAt = now }
        completedEvents = updated
    }

    func restoreEvent(_ key: String, untick: Bool) {
        if untick { completedEvents[key] = nil } else { completedEvents[key]?.clearedAt = nil }
    }

    func isCleared(_ ev: CalEvent) -> Bool { completedEvents["e|\(ev.id)"]?.clearedAt != nil }
}
