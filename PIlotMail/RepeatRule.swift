import Foundation

/// When something repeats. Shared by routines and repeating to-dos.
///
/// Examples:
/// - Shave every other day: `.everyNDays(2)`
/// - Move the car on the 1st and 3rd Tuesday and Thursday: `.monthlyNth(ordinals: [1, 3], weekdays: [3, 5])`
/// - Weekdays: `.weekly(weekdays: [2, 3, 4, 5, 6], everyNWeeks: 1)`
struct RepeatRule: Codable, Hashable, Sendable {
    enum Kind: String, Codable, CaseIterable, Identifiable, Sendable {
        case daily = "Every day"
        case everyNDays = "Every few days"
        case weekly = "On certain weekdays"
        case monthlyNth = "Certain weeks of the month"
        case monthlyDays = "Certain days of the month"
        var id: String { rawValue }
    }
    var kind: Kind = .daily
    var interval = 1                    // every N days / N weeks
    var weekdays: Set<Int> = []         // 1 = Sunday … 7 = Saturday
    var ordinals: Set<Int> = []         // 1st…4th, and -1 = last
    var monthDays: Set<Int> = []        // 1…31
    var anchor = Calendar.current.startOfDay(for: Date())   // counts "every N" from here
    /// "Every 2 days" counts from when you last did it, not from the calendar (good for things like shaving).
    var fromLastDone = false

    static var daily: RepeatRule { RepeatRule(kind: .daily) }

    static func everyNDays(_ n: Int, fromLastDone: Bool = false) -> RepeatRule {
        RepeatRule(kind: n == 1 ? .daily : .everyNDays, interval: n, fromLastDone: fromLastDone)
    }
    static func weekly(_ days: Set<Int>, everyNWeeks: Int = 1) -> RepeatRule {
        RepeatRule(kind: .weekly, interval: everyNWeeks, weekdays: days)
    }
    static func monthlyNth(ordinals: Set<Int>, weekdays: Set<Int>) -> RepeatRule {
        RepeatRule(kind: .monthlyNth, weekdays: weekdays, ordinals: ordinals)
    }

    // MARK: Does it happen on this day?

    func occurs(on day: Date, lastDone: Date? = nil) -> Bool {
        let cal = Calendar.current
        let d = cal.startOfDay(for: day)
        let weekday = cal.component(.weekday, from: d)
        switch kind {
        case .daily:
            return true
        case .everyNDays:
            let n = max(1, interval)
            if fromLastDone, let last = lastDone {
                // Due once N days have passed since you last did it (and every day after, until done).
                let since = cal.dateComponents([.day], from: cal.startOfDay(for: last), to: d).day ?? 0
                return since >= n
            }
            let diff = cal.dateComponents([.day], from: cal.startOfDay(for: anchor), to: d).day ?? 0
            return diff >= 0 ? diff % n == 0 : (-diff) % n == 0
        case .weekly:
            guard weekdays.contains(weekday) else { return false }
            let n = max(1, interval)
            if n == 1 { return true }
            let startWeek = cal.dateInterval(of: .weekOfYear, for: anchor)?.start ?? anchor
            let thisWeek = cal.dateInterval(of: .weekOfYear, for: d)?.start ?? d
            let weeks = (cal.dateComponents([.day], from: startWeek, to: thisWeek).day ?? 0) / 7
            return weeks % n == 0
        case .monthlyNth:
            guard weekdays.contains(weekday) else { return false }
            let dayOfMonth = cal.component(.day, from: d)
            let nth = (dayOfMonth - 1) / 7 + 1                       // 1st, 2nd, 3rd…
            let daysInMonth = cal.range(of: .day, in: .month, for: d)?.count ?? 30
            let isLast = dayOfMonth + 7 > daysInMonth
            return ordinals.contains(nth) || (isLast && ordinals.contains(-1))
        case .monthlyDays:
            let dayOfMonth = cal.component(.day, from: d)
            let daysInMonth = cal.range(of: .day, in: .month, for: d)?.count ?? 30
            // "The 31st" also means the last day in shorter months.
            return monthDays.contains(dayOfMonth) || (dayOfMonth == daysInMonth && monthDays.contains { $0 > daysInMonth })
        }
    }

    /// The next day it happens, on or after `from` (looks up to 400 days ahead).
    func next(onOrAfter from: Date, lastDone: Date? = nil) -> Date? {
        let cal = Calendar.current
        var d = cal.startOfDay(for: from)
        for _ in 0..<400 {
            if occurs(on: d, lastDone: lastDone) { return d }
            d = cal.date(byAdding: .day, value: 1, to: d)!
        }
        return nil
    }

    /// The next day strictly after `day`.
    func next(after day: Date, lastDone: Date? = nil) -> Date? {
        next(onOrAfter: Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: day))!,
             lastDone: lastDone)
    }

    // MARK: Words

    var summary: String {
        let names = Calendar.current.weekdaySymbols                  // Sunday…
        func days(_ s: Set<Int>) -> String {
            let sorted = s.sorted { ($0 + 5) % 7 < ($1 + 5) % 7 }    // Monday first
            if Set(sorted) == [2, 3, 4, 5, 6] { return "weekdays" }
            if Set(sorted) == [1, 7] { return "weekends" }
            return Self.list(sorted.map { names[$0 - 1] })
        }
        switch kind {
        case .daily: return "Every day"
        case .everyNDays:
            let base = interval == 2 ? "Every other day" : "Every \(interval) days"
            return fromLastDone ? base + ", counting from when you last did it" : base
        case .weekly:
            if weekdays.isEmpty { return "Pick some weekdays" }
            if interval == 1 { return "Every \(days(weekdays))" }
            return (interval == 2 ? "Every other week on " : "Every \(interval) weeks on ") + days(weekdays)
        case .monthlyNth:
            if weekdays.isEmpty || ordinals.isEmpty { return "Pick weeks and weekdays" }
            let ords = ordinals.sorted { ($0 == -1 ? 9 : $0) < ($1 == -1 ? 9 : $1) }.map { Self.ordinal($0) }
            return "The \(Self.list(ords)) \(days(weekdays)) of the month"
        case .monthlyDays:
            if monthDays.isEmpty { return "Pick days of the month" }
            return "On the \(Self.list(monthDays.sorted().map { Self.ordinal($0) })) of each month"
        }
    }

    static func ordinal(_ n: Int) -> String {
        if n == -1 { return "last" }
        let suffix: String
        switch n % 100 {
        case 11, 12, 13: suffix = "th"
        default: suffix = [1: "st", 2: "nd", 3: "rd"][n % 10] ?? "th"
        }
        return "\(n)\(suffix)"
    }

    static func list(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0]) and \(items[1])"
        default: return items.dropLast().joined(separator: ", ") + " and " + items.last!
        }
    }
}

extension RepeatRule {
    /// Turns a calendar's RRULE ("FREQ=MONTHLY;BYDAY=1TU,3TU,1TH,3TH") into a rule, for the common cases.
    init?(rrule raw: String, start: Date) {
        let body = raw.hasPrefix("RRULE:") ? String(raw.dropFirst(6)) : raw
        var parts: [String: String] = [:]
        for p in body.split(separator: ";") {
            let kv = p.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { parts[kv[0].uppercased()] = kv[1].uppercased() }
        }
        let codes = ["SU": 1, "MO": 2, "TU": 3, "WE": 4, "TH": 5, "FR": 6, "SA": 7]
        let interval = Int(parts["INTERVAL"] ?? "1") ?? 1
        self.init()
        anchor = Calendar.current.startOfDay(for: start)
        switch parts["FREQ"] {
        case "DAILY":
            kind = interval == 1 ? .daily : .everyNDays
            self.interval = interval
        case "WEEKLY":
            kind = .weekly
            self.interval = interval
            let days = (parts["BYDAY"] ?? "").split(separator: ",").compactMap { codes[String($0.suffix(2))] }
            weekdays = days.isEmpty ? [Calendar.current.component(.weekday, from: start)] : Set(days)
        case "MONTHLY":
            if let byday = parts["BYDAY"] {
                kind = .monthlyNth
                for item in byday.split(separator: ",") {
                    let code = String(item.suffix(2))
                    let num = Int(item.dropLast(2)) ?? Int(parts["BYSETPOS"] ?? "") ?? 1
                    if let w = codes[code] { weekdays.insert(w) }
                    ordinals.insert(num)
                }
            } else {
                kind = .monthlyDays
                let days = (parts["BYMONTHDAY"] ?? "").split(separator: ",").compactMap { Int($0) }
                monthDays = days.isEmpty ? [Calendar.current.component(.day, from: start)] : Set(days)
            }
        default:
            return nil
        }
    }
}

