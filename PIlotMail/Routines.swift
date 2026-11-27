import SwiftUI
import EventKit

/// Something you do on a schedule, kept apart from your calendar so the calendar shows what's special.
/// - Habit: something to tick off ("Move the car", "Shave").
/// - Time block: shapes the day, nothing to tick ("Work 9–5").
struct Routine: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        case habit = "Something to tick off"
        case block = "A time block"
        var id: String { rawValue }
        var icon: String { self == .habit ? "checkmark.circle" : "rectangle.split.3x1" }
    }

    var id = UUID().uuidString
    var title: String
    var kind: Kind = .habit
    var rule: RepeatRule?                 // nil = follow the linked calendar events exactly
    var calendarSeries: [String] = []     // repeating calendar series moved in here (CalEvent.seriesKey)
    var startMinutes: Int?                // time of day, minutes after midnight (nil = any time that day)
    var durationMinutes = 30
    var colorHex = "#7B61FF"
    var notes = ""
    var remind = true                     // notify at the start time
    var paused = false
    var doneDays: Set<String> = []        // DayRhythm.dayKey of each day you did it
    var lastDone: Date?
    var createdAt = Date()
    var autoDetected = false              // moved in by "spot routines" (shown for review)

    var fromCalendar: Bool { !calendarSeries.isEmpty }
}

/// One time a routine happens.
struct RoutineOccurrence: Identifiable, Hashable {
    let routine: Routine
    let day: Date
    let start: Date?
    let end: Date?
    var id: String { "\(routine.id)|\(DayRhythm.dayKey(day))" }
}

@MainActor @Observable
final class RoutineStore {
    static let shared = RoutineStore()

    private(set) var routines: [Routine] = [] { didSet { routinesVersion &+= 1 } }
    @ObservationIgnored private var routinesVersion = 0

    // Remembered answers for `occurrences(on:)` (4.4.1). The screens ask for the same days many times
    // per redraw (streaks look back a year, "next time" looks ahead four months), and each answer used to
    // go through every calendar event. Now each day is worked out once, until events or routines change.
    @ObservationIgnored private var occurrenceCache: [Date: [RoutineOccurrence]] = [:]
    @ObservationIgnored private var seriesIndex: [String: [CalEvent]] = [:]   // series key -> its events
    @ObservationIgnored private var cacheStamp: (events: Int, routines: Int, today: Date, months: Int)?

    /// Clears the remembered answers if the events, the routines or the date have changed.
    private func refreshCache(_ model: AppModel) {
        let today = Calendar.current.startOfDay(for: Date())
        if let s = cacheStamp, s.events == model.eventsVersion, s.routines == routinesVersion, s.today == today, s.months == model.cascadeMonths { return }
        occurrenceCache = [:]
        var index: [String: [CalEvent]] = [:]
        for ev in model.events { if let k = ev.seriesKey { index[k, default: []].append(ev) } }
        seriesIndex = index
        cacheStamp = (model.eventsVersion, routinesVersion, today, model.cascadeMonths)
    }
    /// Calendar series you said are not routines (or un-routined): never moved in again automatically.
    private(set) var notRoutine: Set<String> = []
    /// Series already looked at by "spot routines" (so each is only considered once).
    private var considered: Set<String> = []
    private var rules: [String: RepeatRule] = [:] { didSet { routinesVersion &+= 1 } }   // series key -> rule from the calendar (cached)
    private var notified: Set<String> = []
    var lastAutoMoved: [String] = []                    // routine IDs moved in by the last automatic check
    var showPage = false                                // asks the main window to open the Routines page
    var detecting = false

    private let d = UserDefaults.standard
    var autoDetect: Bool {
        get { d.object(forKey: "autoDetectRoutines") as? Bool ?? true }
        set { d.set(newValue, forKey: "autoDetectRoutines") }
    }

    private init() {
        if let data = d.data(forKey: "routines"), let r = try? JSONDecoder().decode([Routine].self, from: data) { routines = r }
        notRoutine = Set(d.stringArray(forKey: "notRoutineSeries") ?? [])
        considered = Set(d.stringArray(forKey: "consideredSeries") ?? [])
    }

    private func save() {
        if let data = try? JSONEncoder().encode(routines) { d.set(data, forKey: "routines") }
        d.set(Array(notRoutine), forKey: "notRoutineSeries")
        d.set(Array(considered), forKey: "consideredSeries")
    }

    // MARK: Which calendar events are routines

    /// Series keys that live in Routines instead of the calendar.
    var routineSeries: Set<String> { Set(routines.flatMap(\.calendarSeries)) }

    func isRoutine(_ ev: CalEvent) -> Bool {
        guard let k = ev.seriesKey else { return false }
        return routineSeries.contains(k)
    }

    func routine(for ev: CalEvent) -> Routine? {
        guard let k = ev.seriesKey else { return nil }
        return routines.first { $0.calendarSeries.contains(k) }
    }

    // MARK: Adding, editing, removing

    func add(_ r: Routine) {
        routines.append(r)
        for s in r.calendarSeries { notRoutine.remove(s) }
        save()
    }

    func update(_ r: Routine) {
        guard let i = routines.firstIndex(where: { $0.id == r.id }) else { return add(r) }
        routines[i] = r
        save()
    }

    /// Moves a repeating calendar event into Routines (the box you tick, or "spot routines").
    @discardableResult
    func makeRoutine(from ev: CalEvent, model: AppModel, auto: Bool = false, kind: Routine.Kind? = nil) -> Routine? {
        guard let key = ev.seriesKey else { return nil }
        if let existing = routine(for: ev) { return existing }
        let cal = Calendar.current
        let mins = ev.allDay ? nil : cal.component(.hour, from: ev.start) * 60 + cal.component(.minute, from: ev.start)
        let length = max(5, Int(ev.end.timeIntervalSince(ev.start) / 60))
        var r = Routine(title: ev.title)
        r.kind = kind ?? Self.guessKind(title: ev.title, minutes: ev.allDay ? 0 : length)
        r.calendarSeries = [key]
        r.startMinutes = mins
        r.durationMinutes = ev.allDay ? 30 : length
        r.colorHex = ev.calendarColor
        r.notes = ev.notes
        r.autoDetected = auto
        r.remind = r.kind == .habit
        considered.insert(key)
        add(r)
        Task { await self.loadRule(for: ev, model: model) }
        return r
    }

    /// Makes a Pilot Mail routine from a one-off event (no calendar link, so the event itself stays put).
    func draft(from ev: CalEvent) -> Routine {
        let cal = Calendar.current
        var r = Routine(title: ev.title)
        r.rule = .weekly([cal.component(.weekday, from: ev.start)])
        r.startMinutes = ev.allDay ? nil : cal.component(.hour, from: ev.start) * 60 + cal.component(.minute, from: ev.start)
        r.durationMinutes = max(5, Int(ev.end.timeIntervalSince(ev.start) / 60))
        r.kind = Self.guessKind(title: ev.title, minutes: r.durationMinutes)
        r.colorHex = ev.calendarColor
        return r
    }

    /// "Not a routine": back to the calendar, and never moved in automatically again.
    func unroutine(_ r: Routine) {
        routines.removeAll { $0.id == r.id }
        for s in r.calendarSeries { notRoutine.insert(s); considered.insert(s) }
        lastAutoMoved.removeAll { $0 == r.id }
        save()
    }

    func delete(_ r: Routine) {
        if r.fromCalendar { unroutine(r) } else { routines.removeAll { $0.id == r.id }; save() }
    }

    func markNotRoutine(_ ev: CalEvent) {
        guard let k = ev.seriesKey else { return }
        notRoutine.insert(k)
        considered.insert(k)
        save()
    }

    static func guessKind(title: String, minutes: Int) -> Routine.Kind {
        let t = title.lowercased()
        let blockWords = ["work", "office", "shift", "school", "class", "commute", "deep work", "focus time", "lunch", "sleep", "gym"]
        if blockWords.contains(where: { t.contains($0) }) && minutes >= 45 { return .block }
        return minutes >= 120 ? .block : .habit
    }

    // MARK: When routines happen

    /// Every routine happening on a day, in time order (any-time ones first).
    func occurrences(on day: Date, model: AppModel) -> [RoutineOccurrence] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        refreshCache(model)
        if let known = occurrenceCache[start] { return known }
        var out: [RoutineOccurrence] = []
        for r in routines where !r.paused {
            if r.fromCalendar && hasEvents(r, model: model, coveringDay: start) {
                // Follow the calendar exactly (it knows about one-off changes and skips).
                for key in r.calendarSeries {
                    for ev in seriesIndex[key] ?? [] where cal.isDate(ev.start, inSameDayAs: start) {
                        out.append(RoutineOccurrence(routine: r, day: start, start: ev.allDay ? nil : ev.start, end: ev.allDay ? nil : ev.end))
                    }
                }
            } else if let rule = r.rule ?? (r.calendarSeries.first.flatMap { rules[$0] }),
                      rule.occurs(on: start, lastDone: r.lastDone) {
                let s = r.startMinutes.flatMap { cal.date(bySettingHour: $0 / 60, minute: $0 % 60, second: 0, of: start) }
                out.append(RoutineOccurrence(routine: r, day: start, start: s, end: s?.addingTimeInterval(Double(r.durationMinutes * 60))))
            }
        }
        let sorted = out.sorted { ($0.start ?? .distantPast, $0.routine.title) < ($1.start ?? .distantPast, $1.routine.title) }
        occurrenceCache[start] = sorted
        return sorted
    }

    /// Whether the calendar's events are loaded for that day (otherwise use the rule).
    private func hasEvents(_ r: Routine, model: AppModel, coveringDay day: Date) -> Bool {
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let loadedUntil = cal.date(byAdding: .month, value: model.cascadeMonths, to: today) ?? today
        return day >= today && day < loadedUntil
    }

    /// The next day (after today) a routine happens.
    func nextDay(_ r: Routine, model: AppModel) -> Date? {
        let cal = Calendar.current
        var day = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        for _ in 0..<120 {
            if occurrences(on: day, model: model).contains(where: { $0.routine.id == r.id }) { return day }
            day = cal.date(byAdding: .day, value: 1, to: day)!
        }
        return nil
    }

    /// A time block happening right now (e.g. "Work, until 5:00").
    func currentBlock(model: AppModel) -> RoutineOccurrence? {
        let now = Date()
        return occurrences(on: now, model: model).first {
            $0.routine.kind == .block && ($0.start ?? .distantFuture) <= now && ($0.end ?? .distantPast) > now
        }
    }

    // MARK: Ticking off

    func isDone(_ r: Routine, on day: Date) -> Bool { r.doneDays.contains(DayRhythm.dayKey(day)) }

    func toggleDone(_ r: Routine, on day: Date) {
        guard var cur = routines.first(where: { $0.id == r.id }) else { return }
        let key = DayRhythm.dayKey(day)
        if cur.doneDays.contains(key) {
            cur.doneDays.remove(key)
            cur.lastDone = cur.doneDays.compactMap(Self.date(fromKey:)).max()
        } else {
            cur.doneDays.insert(key)
            cur.lastDone = max(cur.lastDone ?? .distantPast, Calendar.current.startOfDay(for: day))
            if cur.doneDays.count > 800 {
                cur.doneDays = Set(cur.doneDays.sorted { (Self.date(fromKey: $0) ?? .distantPast) > (Self.date(fromKey: $1) ?? .distantPast) }.prefix(400))
            }
        }
        update(cur)
    }

    /// How many times in a row it's been done (counting back from today or yesterday).
    func streak(_ r: Routine, model: AppModel) -> Int {
        let cal = Calendar.current
        var day = cal.startOfDay(for: Date())
        if !isDone(r, on: day) { day = cal.date(byAdding: .day, value: -1, to: day)! }
        var count = 0
        for _ in 0..<366 {
            let happens = occurrences(on: day, model: model).contains { $0.routine.id == r.id }
            if happens {
                if isDone(r, on: day) { count += 1 } else { break }
            }
            day = cal.date(byAdding: .day, value: -1, to: day)!
        }
        return count
    }

    static func date(fromKey k: String) -> Date? {
        let p = k.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: p[0], month: p[1], day: p[2]))
    }

    // MARK: Reminders (called every 20 seconds by DayRhythm)

    func tick(model: AppModel) {
        let now = Date()
        for o in occurrences(on: now, model: model) where o.routine.kind == .habit && o.routine.remind {
            guard let s = o.start, s <= now, now.timeIntervalSince(s) < 90, !isDone(o.routine, on: now),
                  !notified.contains(o.id) else { continue }
            notified.insert(o.id)
            Notifier.now(title: o.routine.title, body: "Routine · tick it off in Pilot Mail when it's done.", level: .normal, group: .todos)
        }
        if notified.count > 500 { notified.removeAll() }
    }

    // MARK: The rule behind a calendar series (for "every 1st and 3rd Tuesday…")

    func rule(for r: Routine) -> RepeatRule? { r.rule ?? r.calendarSeries.first.flatMap { rules[$0] } }

    func loadRule(for ev: CalEvent, model: AppModel) async {
        guard let key = ev.seriesKey, rules[key] == nil, let series = ev.seriesID else { return }
        if ev.account == AppleCalendar.accountKey {
            if let rule = AppleCalendar.rule(forSeries: series, start: ev.start) { rules[key] = rule }
        } else if let c = model.clients[ev.account],
                  let raw = try? await CalendarAPI(client: c).recurrence(calendarID: ev.calendarID, eventID: series)
                    .first(where: { $0.hasPrefix("RRULE") }),
                  let rule = RepeatRule(rrule: raw, start: ev.start) {
            rules[key] = rule
        }
    }

    /// Loads the rules for every calendar-linked routine (once per launch).
    func loadAllRules(model: AppModel) async {
        for r in routines where r.fromCalendar {
            if let ev = model.events.first(where: { $0.seriesKey.map(r.calendarSeries.contains) == true }) {
                await loadRule(for: ev, model: model)
            }
        }
    }

    // MARK: Spotting routines in the calendar

    /// Repeating series in the calendar that aren't routines yet and haven't been ruled out.
    func candidates(model: AppModel) -> [CalEvent] {
        var seen = Set<String>()
        var out: [CalEvent] = []
        let taken = routineSeries
        let today = Calendar.current.startOfDay(for: Date())
        // Only series that still have dates coming up (the calendar now also loads the last few weeks, for the month view).
        for ev in model.events.sorted(by: { $0.start < $1.start }) where ev.end >= today {
            guard let k = ev.seriesKey, !taken.contains(k), !notRoutine.contains(k), seen.insert(k).inserted else { continue }
            out.append(ev)
        }
        return out
    }

    /// Looks at repeating events you haven't sorted yet and moves the ones that are clearly routines.
    /// Meetings with other people are never moved. Uses Apple Intelligence when available, otherwise
    /// a careful word list (only obvious ones like "Move car", "Take meds", "Work").
    func detect(model: AppModel) async {
        guard autoDetect, !detecting else { return }
        let fresh = candidates(model: model).filter { $0.attendeeCount == 0 && !considered.contains($0.seriesKey!) }
        guard !fresh.isEmpty else { return }
        detecting = true
        defer { detecting = false }

        var verdicts: [String: Routine.Kind?] = [:]    // series key -> kind (nil = not a routine)
        if TaskWriter.isAvailable {
            let items = fresh.prefix(40).map { ev in
                (key: ev.seriesKey!, title: ev.title,
                 minutes: ev.allDay ? 0 : Int(ev.end.timeIntervalSince(ev.start) / 60))
            }
            if let ai = await TaskWriter.classifyRoutines(items.map { (title: $0.title, minutes: $0.minutes) }) {
                for (i, item) in items.enumerated() where i < ai.count {
                    verdicts[item.key] = .some(ai[i])
                }
            }
        }
        for ev in fresh where verdicts[ev.seriesKey!] == nil {
            verdicts[ev.seriesKey!] = Self.looksLikeRoutine(ev.title)
                ? Self.guessKind(title: ev.title, minutes: Int(ev.end.timeIntervalSince(ev.start) / 60)) : Optional<Routine.Kind>.none
        }

        var moved: [String] = []
        for ev in fresh {
            let key = ev.seriesKey!
            considered.insert(key)
            if let verdict = verdicts[key], let kind = verdict,
               let r = makeRoutine(from: ev, model: model, auto: true, kind: kind) {
                moved.append(r.id)
            }
        }
        save()
        if !moved.isEmpty { lastAutoMoved = moved }
    }

    static func looksLikeRoutine(_ title: String) -> Bool {
        let t = title.lowercased()
        // Whole words only, so "Workshop" isn't "work" and "Brunch with Sam" isn't "run".
        let tokens = Set(t.split { !$0.isLetter }.map(String.init))
        let single: Set<String> = ["meds", "medication", "pills", "vitamins", "shave", "shaving", "laundry", "trash", "garbage",
                                   "recycling", "bins", "meditate", "meditation", "journal", "journaling", "workout", "gym",
                                   "stretch", "stretching", "yoga", "run", "work", "commute", "chores", "bedtime",
                                   "breakfast", "lunch", "dinner", "floss", "practice"]
        let phrases = ["move car", "move the car", "street sweep", "street cleaning", "take meds", "water plants", "feed the",
                       "walk the dog", "dog walk", "work out", "clean the", "cleaning", "pay rent", "pay bills", "weekly review",
                       "plan the week", "wind down", "wake up", "brush teeth"]
        return !tokens.isDisjoint(with: single) || phrases.contains { t.contains($0) }
    }
}

// MARK: - Calendar helpers for rules

extension CalendarAPI {
    private struct Master: Decodable, Sendable { let recurrence: [String]? }

    /// The RRULE lines of a repeating event's series.
    func recurrence(calendarID: String, eventID: String) async throws -> [String] {
        try await client.get(Master.self, "https://www.googleapis.com/calendar/v3/calendars/\(Self.enc(calendarID))/events/\(eventID)")
            .recurrence ?? []
    }
}

extension AppleCalendar {
    /// The repeat rule of an Apple Calendar series, in Pilot Mail's terms.
    static func rule(forSeries id: String, start: Date) -> RepeatRule? {
        guard let e = store.calendarItem(withIdentifier: id) as? EKEvent,
              let r = e.recurrenceRules?.first else { return nil }
        var rule = RepeatRule()
        rule.anchor = Calendar.current.startOfDay(for: start)
        rule.interval = max(1, r.interval)
        switch r.frequency {
        case .daily: rule.kind = r.interval == 1 ? .daily : .everyNDays
        case .weekly:
            rule.kind = .weekly
            rule.weekdays = Set((r.daysOfTheWeek ?? []).map { $0.dayOfTheWeek.rawValue })
            if rule.weekdays.isEmpty { rule.weekdays = [Calendar.current.component(.weekday, from: start)] }
        case .monthly:
            if let days = r.daysOfTheWeek, !days.isEmpty {
                rule.kind = .monthlyNth
                rule.weekdays = Set(days.map { $0.dayOfTheWeek.rawValue })
                rule.ordinals = Set(days.map { $0.weekNumber == 0 ? 1 : $0.weekNumber })
                if let pos = r.setPositions, !pos.isEmpty { rule.ordinals = Set(pos.map(\.intValue)) }
            } else {
                rule.kind = .monthlyDays
                rule.monthDays = Set((r.daysOfTheMonth ?? []).map(\.intValue))
                if rule.monthDays.isEmpty { rule.monthDays = [Calendar.current.component(.day, from: start)] }
            }
        default: return nil
        }
        return rule
    }
}
