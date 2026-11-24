import SwiftUI
import EventKit

// MARK: - Repeating calendar events
//
// The options follow what Google Calendar, Apple Calendar, Fantastical and Outlook have settled on:
// quick picks worded for the event's own date ("Every week on Tuesday", "Every month on the fourth Tuesday"),
// plus Custom: every N days/weeks/months/years, which weekdays, monthly by date or by weekday,
// and an end (never, on a date, or after N times). Changing a repeating event asks: this event, or all of them.

struct EventRepeat: Hashable, Sendable {
    enum Freq: String, CaseIterable, Identifiable, Sendable {
        case daily, weekly, monthly, yearly
        var id: String { rawValue }
        func unit(_ n: Int) -> String {
            let base = ["daily": "day", "weekly": "week", "monthly": "month", "yearly": "year"][rawValue]!
            return n == 1 ? base : base + "s"
        }
    }
    enum End: Hashable, Sendable {
        case never
        case on(Date)
        case after(Int)
    }

    var freq: Freq = .weekly
    var interval = 1
    var weekdays: Set<Int> = []        // weekly: 1 = Sunday … 7 = Saturday (empty = the event's own day)
    var nth: Int? = nil                // monthly: nil = same date each month; 1…4 or -1 (last) = that weekday
    var end: End = .never

    // MARK: Quick picks for an event starting on `start`

    struct Preset: Identifiable {
        let label: String
        let rule: EventRepeat?
        var id: String { label }
    }

    static func presets(for start: Date) -> [Preset] {
        let cal = Calendar.current
        let wd = cal.component(.weekday, from: start)
        let dayName = cal.weekdaySymbols[wd - 1]
        let ord = ordinal(of: start)
        var out: [Preset] = [
            Preset(label: "Does not repeat", rule: nil),
            Preset(label: "Every day", rule: EventRepeat(freq: .daily)),
            Preset(label: "Every weekday (Monday to Friday)", rule: EventRepeat(freq: .weekly, weekdays: [2, 3, 4, 5, 6])),
            Preset(label: "Every week on \(dayName)", rule: EventRepeat(freq: .weekly, weekdays: [wd])),
            Preset(label: "Every 2 weeks on \(dayName)", rule: EventRepeat(freq: .weekly, interval: 2, weekdays: [wd])),
            Preset(label: "Every month on the \(dayOrdinal(cal.component(.day, from: start)))", rule: EventRepeat(freq: .monthly)),
        ]
        if ord <= 4 {
            out.append(Preset(label: "Every month on the \(ordinalWord(ord)) \(dayName)", rule: EventRepeat(freq: .monthly, nth: ord)))
        }
        if isLastWeekdayOfMonth(start) {
            out.append(Preset(label: "Every month on the last \(dayName)", rule: EventRepeat(freq: .monthly, nth: -1)))
        }
        out.append(Preset(label: "Every year on \(start.formatted(.dateTime.month(.wide).day()))", rule: EventRepeat(freq: .yearly)))
        return out
    }

    /// "Every 2 weeks on Tue, Thu, until Mar 1, 2027"
    func summary(start: Date) -> String {
        let cal = Calendar.current
        var s = interval == 1 ? "Every \(freq.unit(1))" : "Every \(interval) \(freq.unit(interval))"
        switch freq {
        case .daily: if interval == 1 { s = "Every day" }
        case .weekly:
            let days = (weekdays.isEmpty ? [cal.component(.weekday, from: start)] : weekdays.sorted())
            if Set(days) == [2, 3, 4, 5, 6] && interval == 1 { s = "Every weekday" }
            else { s += " on " + days.map { cal.shortWeekdaySymbols[$0 - 1] }.joined(separator: ", ") }
        case .monthly:
            if let nth {
                s += " on the \(nth == -1 ? "last" : Self.ordinalWord(nth)) \(cal.weekdaySymbols[cal.component(.weekday, from: start) - 1])"
            } else {
                s += " on the \(Self.dayOrdinal(cal.component(.day, from: start)))"
            }
        case .yearly:
            s += " on \(start.formatted(.dateTime.month(.wide).day()))"
        }
        switch end {
        case .never: break
        case .on(let d): s += ", until \(d.formatted(date: .abbreviated, time: .omitted))"
        case .after(let n): s += ", \(n) time\(n == 1 ? "" : "s")"
        }
        return s
    }

    // MARK: Google (RRULE)

    private static let codes = ["SU", "MO", "TU", "WE", "TH", "FR", "SA"]

    func rrule(start: Date, allDay: Bool) -> String {
        let cal = Calendar.current
        var p = ["FREQ=\(freq.rawValue.uppercased())"]
        if interval > 1 { p.append("INTERVAL=\(interval)") }
        let wd = cal.component(.weekday, from: start)
        switch freq {
        case .weekly:
            let days = weekdays.isEmpty ? [wd] : weekdays.sorted()
            p.append("BYDAY=" + days.map { Self.codes[$0 - 1] }.joined(separator: ","))
        case .monthly:
            if let nth { p.append("BYDAY=\(nth)\(Self.codes[wd - 1])") }
            else { p.append("BYMONTHDAY=\(cal.component(.day, from: start))") }
        default: break
        }
        switch end {
        case .never: break
        case .after(let n): p.append("COUNT=\(max(1, n))")
        case .on(let d):
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            if allDay {
                f.dateFormat = "yyyyMMdd"
                p.append("UNTIL=\(f.string(from: d))")
            } else {
                f.timeZone = TimeZone(identifier: "UTC")
                f.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
                let endOfDay = cal.date(bySettingHour: 23, minute: 59, second: 59, of: d) ?? d
                p.append("UNTIL=\(f.string(from: endOfDay))")
            }
        }
        return "RRULE:" + p.joined(separator: ";")
    }

    init(freq: Freq = .weekly, interval: Int = 1, weekdays: Set<Int> = [], nth: Int? = nil, end: End = .never) {
        self.freq = freq; self.interval = interval; self.weekdays = weekdays; self.nth = nth; self.end = end
    }

    init?(rrule raw: String) {
        let body = raw.uppercased().hasPrefix("RRULE:") ? String(raw.dropFirst(6)) : raw
        var parts: [String: String] = [:]
        for item in body.split(separator: ";") {
            let kv = item.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { parts[kv[0].uppercased()] = kv[1].uppercased() }
        }
        guard let f = parts["FREQ"].flatMap({ Freq(rawValue: $0.lowercased()) }) else { return nil }
        self.init(freq: f, interval: Int(parts["INTERVAL"] ?? "1") ?? 1)
        if let byday = parts["BYDAY"] {
            for item in byday.split(separator: ",") {
                let code = String(item.suffix(2))
                if let i = Self.codes.firstIndex(of: code) { weekdays.insert(i + 1) }
                if f == .monthly, let n = Int(item.dropLast(2)) { nth = n }
            }
            if f == .monthly && nth == nil, let pos = parts["BYSETPOS"].flatMap(Int.init) { nth = pos }
            if f == .monthly { weekdays = [] }
        }
        if let c = parts["COUNT"].flatMap(Int.init) { end = .after(c) }
        else if let u = parts["UNTIL"] {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = u.hasSuffix("Z") ? TimeZone(identifier: "UTC") : .current
            f.dateFormat = u.count > 8 ? (u.hasSuffix("Z") ? "yyyyMMdd'T'HHmmss'Z'" : "yyyyMMdd'T'HHmmss") : "yyyyMMdd"
            if let d = f.date(from: u) { end = .on(d) }
        }
    }

    // MARK: Apple Calendar (EventKit)

    func ekRule(start: Date) -> EKRecurrenceRule {
        let cal = Calendar.current
        let freqs: [Freq: EKRecurrenceFrequency] = [.daily: .daily, .weekly: .weekly, .monthly: .monthly, .yearly: .yearly]
        let wd = cal.component(.weekday, from: start)
        var days: [EKRecurrenceDayOfWeek]?
        var monthDays: [NSNumber]?
        switch freq {
        case .weekly:
            days = (weekdays.isEmpty ? [wd] : weekdays.sorted()).compactMap { EKWeekday(rawValue: $0).map { EKRecurrenceDayOfWeek($0) } }
        case .monthly:
            if let nth, let w = EKWeekday(rawValue: wd) { days = [EKRecurrenceDayOfWeek(w, weekNumber: nth)] }
            else { monthDays = [NSNumber(value: cal.component(.day, from: start))] }
        default: break
        }
        let ekEnd: EKRecurrenceEnd?
        switch end {
        case .never: ekEnd = nil
        case .on(let d): ekEnd = EKRecurrenceEnd(end: cal.date(bySettingHour: 23, minute: 59, second: 59, of: d) ?? d)
        case .after(let n): ekEnd = EKRecurrenceEnd(occurrenceCount: max(1, n))
        }
        return EKRecurrenceRule(recurrenceWith: freqs[freq]!, interval: max(1, interval), daysOfTheWeek: days,
                                daysOfTheMonth: monthDays, monthsOfTheYear: nil, weeksOfTheYear: nil,
                                daysOfTheYear: nil, setPositions: nil, end: ekEnd)
    }

    init?(ek r: EKRecurrenceRule) {
        let map: [EKRecurrenceFrequency: Freq] = [.daily: .daily, .weekly: .weekly, .monthly: .monthly, .yearly: .yearly]
        guard let f = map[r.frequency] else { return nil }
        self.init(freq: f, interval: max(1, r.interval))
        if f == .weekly { weekdays = Set((r.daysOfTheWeek ?? []).map { $0.dayOfTheWeek.rawValue }) }
        if f == .monthly, let d = r.daysOfTheWeek?.first { nth = d.weekNumber == 0 ? (r.setPositions?.first?.intValue ?? 1) : d.weekNumber }
        if let e = r.recurrenceEnd {
            if let d = e.endDate { end = .on(d) } else if e.occurrenceCount > 0 { end = .after(e.occurrenceCount) }
        }
    }

    // MARK: Helpers

    static func ordinal(of date: Date) -> Int { (Calendar.current.component(.day, from: date) - 1) / 7 + 1 }

    static func isLastWeekdayOfMonth(_ date: Date) -> Bool {
        let cal = Calendar.current
        guard let next = cal.date(byAdding: .day, value: 7, to: date) else { return false }
        return cal.component(.month, from: next) != cal.component(.month, from: date)
    }

    static func ordinalWord(_ n: Int) -> String { ["", "first", "second", "third", "fourth", "fifth"][max(0, min(5, n))] }

    static func dayOrdinal(_ d: Int) -> String {
        let suffix = (11...13).contains(d % 100) ? "th" : (["th", "st", "nd", "rd"] + Array(repeating: "th", count: 6))[d % 10]
        return "\(d)\(suffix)"
    }
}

/// Which events a change applies to.
enum EventScope { case single, series }

// MARK: - The Repeat row in the event editor

struct RepeatRow: View {
    @Binding var rule: EventRepeat?
    let start: Date
    var loading = false
    @State private var custom = false

    var body: some View {
        LabeledContent("Repeat") {
            HStack(spacing: 6) {
                if loading { ProgressView().controlSize(.small) }
                Menu(rule?.summary(start: start) ?? "Does not repeat") {
                    ForEach(EventRepeat.presets(for: start)) { p in
                        Button(p.label) { rule = p.rule.map { preset -> EventRepeat in var r = preset; r.end = rule?.end ?? .never; return r } }
                    }
                    Divider()
                    Button("Custom…") { custom = true }
                }
                .fixedSize()
            }
        }
        .sheet(isPresented: $custom) {
            CustomRepeatSheet(rule: rule ?? EventRepeat(freq: .weekly, weekdays: [Calendar.current.component(.weekday, from: start)]),
                              start: start) { rule = $0 }
        }
    }
}

/// Custom: every N days/weeks/months/years, which weekdays, monthly by date or weekday, and when it ends.
struct CustomRepeatSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var rule: EventRepeat
    let start: Date
    let done: (EventRepeat) -> Void
    @State private var endKind = 0          // 0 never, 1 on date, 2 after N
    @State private var endDate = Date()
    @State private var endCount = 10

    var body: some View {
        let cal = Calendar.current
        let wd = cal.component(.weekday, from: start)
        let dayName = cal.weekdaySymbols[wd - 1]
        VStack(alignment: .leading, spacing: 0) {
            Form {
                Section("Repeat every") {
                    HStack {
                        Stepper(value: $rule.interval, in: 1...99) {
                            TextField("", value: $rule.interval, format: .number)
                                .labelsHidden().textFieldStyle(.roundedBorder).frame(width: 50)
                        }
                        Picker("", selection: $rule.freq) {
                            ForEach(EventRepeat.Freq.allCases) { Text($0.unit(rule.interval)).tag($0) }
                        }
                        .labelsHidden().fixedSize()
                        Spacer()
                    }
                    if rule.freq == .weekly {
                        HStack(spacing: 4) {
                            ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { d in
                                let on = rule.weekdays.contains(d) || (rule.weekdays.isEmpty && d == wd)
                                Button(String(cal.veryShortWeekdaySymbols[d - 1])) {
                                    var set = rule.weekdays.isEmpty ? [wd] : rule.weekdays
                                    if set.contains(d) { if set.count > 1 { set.remove(d) } } else { set.insert(d) }
                                    rule.weekdays = set
                                }
                                .frame(width: 30, height: 26)
                                .background(Circle().fill(on ? Color.accentColor : Color.secondary.opacity(0.12)))
                                .foregroundStyle(on ? .white : .primary)
                                .buttonStyle(.plain)
                                .help(cal.weekdaySymbols[d - 1])
                            }
                        }
                    }
                    if rule.freq == .monthly {
                        Picker("On", selection: $rule.nth) {
                            Text("Day \(cal.component(.day, from: start)) of the month").tag(Int?.none)
                            if EventRepeat.ordinal(of: start) <= 4 {
                                Text("The \(EventRepeat.ordinalWord(EventRepeat.ordinal(of: start))) \(dayName)")
                                    .tag(Int?.some(EventRepeat.ordinal(of: start)))
                            }
                            if EventRepeat.isLastWeekdayOfMonth(start) { Text("The last \(dayName)").tag(Int?.some(-1)) }
                        }
                    }
                }
                Section("Ends") {
                    Picker("", selection: $endKind) {
                        Text("Never").tag(0)
                        Text("On a date").tag(1)
                        Text("After a number of times").tag(2)
                    }
                    .pickerStyle(.radioGroup)
                    .labelsHidden()
                    if endKind == 1 {
                        DatePicker("Last day", selection: $endDate, in: start..., displayedComponents: .date)
                    }
                    if endKind == 2 {
                        Stepper("\(endCount) time\(endCount == 1 ? "" : "s")", value: $endCount, in: 1...500)
                    }
                }
                Section {
                    Label(current.summary(start: start), systemImage: "repeat").foregroundStyle(Color.accentColor)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Done") { done(current); dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        .frame(width: 420, height: 470)
        .onAppear {
            switch rule.end {
            case .never: endKind = 0
            case .on(let d): endKind = 1; endDate = d
            case .after(let n): endKind = 2; endCount = n
            }
            if endKind != 1 { endDate = Calendar.current.date(byAdding: .month, value: 3, to: start) ?? start }
        }
    }

    private var current: EventRepeat {
        var r = rule
        r.interval = max(1, r.interval)
        r.end = endKind == 1 ? .on(endDate) : endKind == 2 ? .after(endCount) : .never
        if r.freq != .weekly { r.weekdays = [] }
        if r.freq != .monthly { r.nth = nil }
        return r
    }
}

// MARK: - Saving repeating events

extension CalendarAPI {
    private struct SeriesMaster: Decodable, Sendable {
        let start: GTime?
        let end: GTime?
        let recurrence: [String]?
    }
    private struct SeriesPatch: Encodable, Sendable {
        let summary: String
        let description: String
        let location: String
        let start: GTime
        let end: GTime
        let recurrence: [String]
    }
    private struct Done: Decodable, Sendable { let id: String }

    /// A series' first start/end and its repeat rule.
    func master(calendarID: String, seriesID: String) async throws -> (start: Date, end: Date, rule: EventRepeat?) {
        let m = try await client.get(SeriesMaster.self, "https://www.googleapis.com/calendar/v3/calendars/\(Self.enc(calendarID))/events/\(seriesID)")
        let s = m.start.flatMap(Self.parse) ?? Date(), e = m.end.flatMap(Self.parse) ?? s
        let rule = (m.recurrence ?? []).first { $0.uppercased().hasPrefix("RRULE") }.flatMap { EventRepeat(rrule: $0) }
        return (s, e, rule)
    }

    /// Changes the whole series. `shift` moves every occurrence by the same amount you moved this one.
    func updateSeries(calendarID: String, seriesID: String, title: String, notes: String, location: String,
                      shift: TimeInterval, length: TimeInterval, allDay: Bool, rule: EventRepeat?) async throws {
        let m = try await master(calendarID: calendarID, seriesID: seriesID)
        let newStart = m.start.addingTimeInterval(shift)
        let newEnd = newStart.addingTimeInterval(max(allDay ? 0 : 300, length))
        let body = Self.body(title: title, start: newStart, end: newEnd, allDay: allDay, location: location, notes: notes)
        let patch = SeriesPatch(summary: body.summary, description: body.description, location: body.location,
                                start: body.start, end: body.end,
                                recurrence: rule.map { [$0.rrule(start: newStart, allDay: allDay)] } ?? [])
        _ = try await client.send("PATCH", "https://www.googleapis.com/calendar/v3/calendars/\(Self.enc(calendarID))/events/\(seriesID)",
                                  body: patch, returning: Done.self)
    }
}

extension AppleCalendar {
    /// The repeat rule of the series an Apple event belongs to.
    static func repeatRule(forSeries id: String) -> EventRepeat? {
        guard let e = store.calendarItem(withIdentifier: id) as? EKEvent, let r = e.recurrenceRules?.first else { return nil }
        return EventRepeat(ek: r)
    }

    /// Saves this occurrence's changes to the whole series (or from this one onward, which is how Apple stores it).
    static func saveSeries(seriesID: String, occurrenceID: String, title: String, start: Date, end: Date, allDay: Bool,
                           location: String, notes: String, rule: EventRepeat?, shift: TimeInterval) throws {
        guard let first = store.calendarItem(withIdentifier: seriesID) as? EKEvent else { return }
        let length = end.timeIntervalSince(start)
        first.title = title
        first.isAllDay = allDay
        first.startDate = first.startDate.addingTimeInterval(shift)
        first.endDate = first.startDate.addingTimeInterval(max(allDay ? 0 : 300, length))
        first.location = location.isEmpty ? nil : location
        first.notes = notes.isEmpty ? nil : notes
        first.recurrenceRules = rule.map { [$0.ekRule(start: first.startDate)] } ?? []
        try store.save(first, span: .futureEvents, commit: true)
    }

    static func deleteSeries(seriesID: String) throws {
        guard let first = store.calendarItem(withIdentifier: seriesID) as? EKEvent else { return }
        try store.remove(first, span: .futureEvents, commit: true)
    }
}

extension AppModel {
    /// Creates or edits an event, including how it repeats. For a repeating event, `scope` says whether
    /// the change is for this occurrence only or the whole series.
    func saveEvent(account: String, calendarID: String, event: CalEvent?, title: String,
                   start: Date, end: Date, allDay: Bool, location: String, notes: String,
                   rule: EventRepeat?, scope: EventScope) async {
        let shift = event.map { start.timeIntervalSince($0.start) } ?? 0
        if let ev = event, scope == .series, let series = ev.seriesID {
            do {
                if account == AppleCalendar.accountKey {
                    try AppleCalendar.saveSeries(seriesID: series, occurrenceID: ev.eventID, title: title, start: start, end: end,
                                                 allDay: allDay, location: location, notes: notes, rule: rule, shift: shift)
                } else if let c = clients[account] {
                    try await CalendarAPI(client: c).updateSeries(calendarID: calendarID, seriesID: series, title: title,
                                                                  notes: notes, location: location, shift: shift,
                                                                  length: end.timeIntervalSince(start), allDay: allDay, rule: rule)
                }
                await refresh()
            } catch { errorMessage = "Couldn't change the repeating event: \(error.localizedDescription)" }
            return
        }
        if let ev = event, ev.seriesID == nil, rule != nil {
            // A one-off event that now repeats: the series starts from this event.
            do {
                if account == AppleCalendar.accountKey {
                    try AppleCalendar.save(calendarID: calendarID, eventID: ev.eventID, title: title, start: start, end: end,
                                           allDay: allDay, location: location, notes: notes, rule: rule)
                } else if let c = clients[account] {
                    var body = CalendarAPI.body(title: title, start: start, end: end, allDay: allDay, location: location, notes: notes)
                    body.recurrence = rule.map { [$0.rrule(start: start, allDay: allDay)] }
                    try await CalendarAPI(client: c).update(calendarID: calendarID, eventID: ev.eventID, body)
                }
                await refresh()
            } catch { errorMessage = error.localizedDescription }
            return
        }
        if event == nil, let rule {
            do {
                if account == AppleCalendar.accountKey {
                    try AppleCalendar.save(calendarID: calendarID, eventID: nil, title: title, start: start, end: end,
                                           allDay: allDay, location: location, notes: notes, rule: rule)
                } else if let c = clients[account] {
                    var body = CalendarAPI.body(title: title, start: start, end: end, allDay: allDay, location: location, notes: notes)
                    body.recurrence = [rule.rrule(start: start, allDay: allDay)]
                    try await CalendarAPI(client: c).create(calendarID: calendarID, body)
                }
                await refresh()
            } catch { errorMessage = error.localizedDescription }
            return
        }
        // Everything else (a one-off event, or just this occurrence) works as before.
        await saveEvent(account: account, calendarID: calendarID, eventID: event?.eventID, title: title,
                        start: start, end: end, allDay: allDay, location: location, notes: notes)
    }

    /// The current repeat rule of an event's series (nil if it doesn't repeat).
    func repeatRule(for ev: CalEvent) async -> EventRepeat? {
        guard let series = ev.seriesID else { return nil }
        if ev.account == AppleCalendar.accountKey { return AppleCalendar.repeatRule(forSeries: series) }
        guard let c = clients[ev.account] else { return nil }
        return try? await CalendarAPI(client: c).master(calendarID: ev.calendarID, seriesID: series).rule
    }

    /// Deletes every occurrence of a repeating event.
    func deleteSeries(_ ev: CalEvent) async {
        guard let series = ev.seriesID else { await deleteEvent(ev); return }
        do {
            if ev.account == AppleCalendar.accountKey {
                try AppleCalendar.deleteSeries(seriesID: series)
            } else if let c = clients[ev.account] {
                try await CalendarAPI(client: c).delete(calendarID: ev.calendarID, eventID: series)
            }
            events.removeAll { $0.seriesID == series && $0.account == ev.account }
        } catch { errorMessage = "Couldn't delete the series: \(error.localizedDescription)" }
    }
}
