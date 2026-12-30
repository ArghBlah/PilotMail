import Foundation

// MARK: - Meeting Availability Finder (next 5 business days across all calendars & email)
// Shared by macOS and iOS targets.

struct AvailabilityOptions: Equatable, Sendable {
    var businessDays: Int = 5
    var startHour: Int = 9
    var startMinute: Int = 0
    var endHour: Int = 17
    var endMinute: Int = 0
    var minimumSlotMinutes: Int = 30
    var bufferMinutes: Int = 0
    var includeToday: Bool = true
    var treatAllDayAsBusy: Bool = false
}

struct AvailabilitySlot: Identifiable, Hashable, Sendable {
    let start: Date
    let end: Date

    var id: String { "\(Int(start.timeIntervalSince1970))-\(Int(end.timeIntervalSince1970))" }

    var durationMinutes: Int { max(0, Int(end.timeIntervalSince(start) / 60)) }

    var formattedRange: String {
        let f = DateFormatter()
        f.timeStyle = .short
        f.dateStyle = .none
        return "\(f.string(from: start)) – \(f.string(from: end))"
    }
}

struct DayAvailability: Identifiable, Equatable, Sendable {
    let day: Date
    let slots: [AvailabilitySlot]
    var id: Date { day }
}

enum AvailabilityFinder {
    /// Returns the next `count` business days (Monday–Friday) starting from `now`.
    /// Skips today if `now` is on a weekend, `!includeToday`, or fewer than 15 minutes remain before `endHour:endMinute`.
    static func nextBusinessDays(
        count: Int = 5,
        from now: Date = Date(),
        includeToday: Bool = true,
        endHour: Int = 17,
        endMinute: Int = 0,
        calendar: Calendar = .current
    ) -> [Date] {
        guard count > 0 else { return [] }
        var days: [Date] = []
        let cursor = calendar.startOfDay(for: now)

        // Check whether today still has usable meeting time left.
        let todayEnd = calendar.date(bySettingHour: endHour, minute: endMinute, second: 0, of: cursor) ?? cursor
        let skipToday = !includeToday || now.addingTimeInterval(15 * 60) >= todayEnd

        var offset = skipToday ? 1 : 0
        while days.count < count && offset < 30 {
            if let d = calendar.date(byAdding: .day, value: offset, to: cursor) {
                let wd = calendar.component(.weekday, from: d)
                // Sunday = 1, Saturday = 7
                if wd != 1 && wd != 7 {
                    days.append(d)
                }
            }
            offset += 1
        }
        return days
    }

    /// Computes free meeting slots for each of the next `options.businessDays` business days,
    /// accounting for all provided calendar events and any extra busy intervals (e.g. unaccepted email invites).
    static func compute(
        events: [CalEvent],
        extraBusy: [DateInterval] = [],
        options: AvailabilityOptions = AvailabilityOptions(),
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [DayAvailability] {
        let days = nextBusinessDays(
            count: options.businessDays,
            from: now,
            includeToday: options.includeToday,
            endHour: options.endHour,
            endMinute: options.endMinute,
            calendar: calendar
        )
        let minSeconds = TimeInterval(max(5, options.minimumSlotMinutes) * 60)
        let buffer = TimeInterval(max(0, options.bufferMinutes) * 60)

        return days.map { day in
            let dayStart = calendar.startOfDay(for: day)
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
            var winStart = calendar.date(bySettingHour: options.startHour, minute: options.startMinute, second: 0, of: dayStart) ?? dayStart
            let winEnd = calendar.date(bySettingHour: options.endHour, minute: options.endMinute, second: 0, of: dayStart) ?? dayEnd

            if calendar.isDate(day, inSameDayAs: now) {
                let rounded = roundUpToNextQuarterHour(now, calendar: calendar)
                winStart = max(winStart, rounded)
            }

            guard winEnd > winStart else {
                return DayAvailability(day: day, slots: [])
            }

            var busy: [DateInterval] = []
            for ev in events {
                guard ev.end > ev.start else { continue }
                if ev.allDay {
                    guard options.treatAllDayAsBusy else { continue }
                    if ev.start < dayEnd && ev.end > dayStart {
                        busy.append(DateInterval(start: winStart, end: winEnd))
                    }
                } else if ev.start < winEnd && ev.end > winStart {
                    let s = max(winStart, ev.start.addingTimeInterval(-buffer))
                    let e = min(winEnd, ev.end.addingTimeInterval(buffer))
                    if e > s { busy.append(DateInterval(start: s, end: e)) }
                }
            }
            for iv in extraBusy where iv.end > iv.start && iv.start < winEnd && iv.end > winStart {
                let s = max(winStart, iv.start.addingTimeInterval(-buffer))
                let e = min(winEnd, iv.end.addingTimeInterval(buffer))
                if e > s { busy.append(DateInterval(start: s, end: e)) }
            }

            let merged = merge(busy)
            var free: [AvailabilitySlot] = []
            var cursor = winStart
            for b in merged {
                if b.start > cursor {
                    let gap = b.start.timeIntervalSince(cursor)
                    if gap >= minSeconds {
                        free.append(AvailabilitySlot(start: cursor, end: b.start))
                    }
                }
                cursor = max(cursor, b.end)
            }
            if winEnd > cursor && winEnd.timeIntervalSince(cursor) >= minSeconds {
                free.append(AvailabilitySlot(start: cursor, end: winEnd))
            }
            return DayAvailability(day: day, slots: free)
        }
    }

    /// Merges overlapping or adjacent busy intervals.
    static func merge(_ intervals: [DateInterval]) -> [DateInterval] {
        let sorted = intervals.sorted { $0.start < $1.start }
        var out: [DateInterval] = []
        for iv in sorted {
            if let last = out.last, iv.start <= last.end {
                out[out.count - 1] = DateInterval(start: last.start, end: max(last.end, iv.end))
            } else {
                out.append(iv)
            }
        }
        return out
    }

    /// Rounds `date` up to the next 15-minute boundary.
    static func roundUpToNextQuarterHour(_ date: Date, calendar: Calendar = .current) -> Date {
        let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let m = comps.minute ?? 0
        let s = comps.second ?? 0
        let base = calendar.date(bySettingHour: comps.hour ?? 0, minute: 0, second: 0, of: date) ?? date
        let quarters = (m % 15 == 0 && s == 0) ? (m / 15) : ((m / 15) + 1)
        return base.addingTimeInterval(TimeInterval(quarters * 15 * 60))
    }

    /// Formats the selected availability into clean, ready-to-send email prose.
    static func formatText(
        _ days: [DayAvailability],
        excludedSlotIDs: Set<String> = [],
        timeZone: TimeZone = .current,
        intro: String? = nil
    ) -> String {
        let tzName = timeZone.abbreviation() ?? timeZone.identifier
        let dayFmt = DateFormatter()
        dayFmt.dateFormat = "EEE, MMM d"
        dayFmt.timeZone = timeZone

        let timeFmt = DateFormatter()
        timeFmt.timeStyle = .short
        timeFmt.dateStyle = .none
        timeFmt.timeZone = timeZone

        var lines: [String] = []
        for d in days {
            let kept = d.slots.filter { !excludedSlotIDs.contains($0.id) }
            guard !kept.isEmpty else { continue }
            let ranges = kept.map { "\(timeFmt.string(from: $0.start)) – \(timeFmt.string(from: $0.end))" }
                .joined(separator: ", ")
            lines.append("• \(dayFmt.string(from: d.day)): \(ranges)")
        }

        if lines.isEmpty {
            return "I don't have any open slots matching those hours over the next \(days.count) business days."
        }
        let header = intro ?? "Here is my availability over the next \(days.count) business days (\(tzName)):"
        return header + "\n\n" + lines.joined(separator: "\n")
    }
}
