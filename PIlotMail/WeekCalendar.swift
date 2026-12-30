import SwiftUI

// MARK: - Week Calendar View (5-day work week or 7-day full week, vertical day columns)

struct WeekCalendarView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("weekViewDays") private var dayCount = 5
    @AppStorage("cascadeShowDue") private var showDue = true
    @Binding var blockRequest: BlockRequest?

    @State private var weekOffset = 0
    @State private var editing: CalEvent?
    @State private var creatingAt: Date?
    @State private var todoDraft: TodoDraft?
    @State private var dropDay: Date?
    @State private var now = Date()

    private let hourHeight: CGFloat = 56
    private let gutterWidth: CGFloat = 54

    private var days: [Date] {
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let baseStart: Date
        if dayCount == 5 {
            // Monday of the current week (weekday: Sun=1, Mon=2 ... Sat=7)
            let wd = cal.component(.weekday, from: today)
            let daysSinceMonday = (wd + 5) % 7
            baseStart = cal.date(byAdding: .day, value: -daysSinceMonday, to: today) ?? today
        } else {
            let wd = cal.component(.weekday, from: today)
            let offset = (wd - cal.firstWeekday + 7) % 7
            baseStart = cal.date(byAdding: .day, value: -offset, to: today) ?? today
        }
        let shifted = cal.date(byAdding: .day, value: weekOffset * 7, to: baseStart) ?? baseStart
        return (0..<dayCount).compactMap { cal.date(byAdding: .day, value: $0, to: shifted) }
    }

    private var visibleEvents: [CalEvent] {
        var included = Set(model.includedAccounts.map(\.email))
        if model.useAppleCalendar { included.insert(AppleCalendar.accountKey) }
        return model.events.filter {
            included.contains($0.account) && !model.isCleared($0) && !RoutineStore.shared.isRoutine($0)
        }
    }

    private var weekRangeTitle: String {
        guard let first = days.first, let last = days.last else { return "" }
        let cal = Calendar.current
        if cal.isDate(first, equalTo: last, toGranularity: .month) {
            return "\(first.formatted(.dateTime.month(.abbreviated).day())) – \(last.formatted(.dateTime.day().year()))"
        }
        if cal.isDate(first, equalTo: last, toGranularity: .year) {
            return "\(first.formatted(.dateTime.month(.abbreviated).day())) – \(last.formatted(.dateTime.month(.abbreviated).day().year()))"
        }
        return "\(first.formatted(.dateTime.month(.abbreviated).day().year())) – \(last.formatted(.dateTime.month(.abbreviated).day().year()))"
    }

    var body: some View {
        let weekDays = days
        let events = visibleEvents
        let hasAllDayStrip = weekDays.contains { d in
            !allDayEvents(on: d, from: events).isEmpty || (showDue && !dueTodos(on: d).isEmpty)
        }

        VStack(spacing: 0) {
            weekHeader
            Divider()
            dayHeaderRow(weekDays)
            if hasAllDayStrip {
                Divider()
                allDayRow(weekDays, events: events)
            }
            Divider()
            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    ZStack(alignment: .topLeading) {
                        HStack(alignment: .top, spacing: 0) {
                            timeGutter
                            ForEach(weekDays, id: \.self) { day in
                                dayColumn(day, events: timedEvents(on: day, from: events))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        // Invisible scroll anchor at 8:00 AM
                        Color.clear
                            .frame(height: 1)
                            .offset(y: 8 * hourHeight)
                            .id("week_scroll_8am")
                    }
                    .frame(height: 24 * hourHeight)
                }
                .themedBackground()
                .onAppear {
                    DispatchQueue.main.async {
                        proxy.scrollTo("week_scroll_8am", anchor: .top)
                    }
                }
            }
        }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60), tolerance: .seconds(10))
                now = Date()
            }
        }
        .sheet(item: $editing) { EventEditor(event: $0) }
        .sheet(isPresented: Binding(get: { creatingAt != nil }, set: { if !$0 { creatingAt = nil } })) {
            EventEditor(event: nil, startAt: creatingAt)
        }
        .sheet(item: $todoDraft) { TodoEditor(draft: $0) }
    }

    // MARK: - Header

    private var weekHeader: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                Button { weekOffset -= 1 } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("Previous week")
                Button("Today") { weekOffset = 0 }
                    .buttonStyle(.bordered).controlSize(.small)
                    .disabled(weekOffset == 0)
                Button { weekOffset += 1 } label: { Image(systemName: "chevron.right") }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help("Next week")
            }
            Text(weekRangeTitle)
                .font(.headline)
            Spacer()
            PilotSegments(
                selection: $dayCount,
                options: [(5, "5 days"), (7, "7 days")]
            )
            .fixedSize()
            .help("Show Monday–Friday (5 days) or the full 7-day week")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func dayHeaderRow(_ weekDays: [Date]) -> some View {
        let cal = Calendar.current
        return HStack(spacing: 0) {
            Color.clear.frame(width: gutterWidth, height: 42)
            ForEach(weekDays, id: \.self) { day in
                let isToday = cal.isDateInToday(day)
                let isWeekend = cal.isDateInWeekend(day)
                HStack(spacing: 6) {
                    Text(day.formatted(.dateTime.weekday(.abbreviated)).uppercased())
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isToday ? Color.accentColor : (isWeekend ? Color.secondary.opacity(0.6) : Color.secondary))
                    Text(day.formatted(.dateTime.day()))
                        .font(.callout.weight(isToday ? .bold : .medium))
                        .foregroundStyle(isToday ? .white : .primary)
                        .frame(width: 26, height: 26)
                        .background {
                            if isToday { Circle().fill(Color.accentColor) }
                        }
                }
                .frame(maxWidth: .infinity, minHeight: 42)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.secondary.opacity(0.16)).frame(width: 0.5)
                }
            }
        }
    }

    private func allDayRow(_ weekDays: [Date], events: [CalEvent]) -> some View {
        HStack(alignment: .top, spacing: 0) {
            Text("All day")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .frame(width: gutterWidth, alignment: .trailing)
                .padding(.trailing, 6)
                .padding(.top, 6)
            ForEach(weekDays, id: \.self) { day in
                let allDay = allDayEvents(on: day, from: events)
                let todos = showDue ? dueTodos(on: day) : []
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(allDay) { ev in
                        let tint = Color(hex: ev.calendarColor)
                        Button { editing = ev } label: {
                            Text(ev.title)
                                .font(.caption2.weight(.medium))
                                .lineLimit(1)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(tint.opacity(0.22), in: RoundedRectangle(cornerRadius: 4))
                                .overlay(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 1.5).fill(tint).frame(width: 3)
                                }
                        }
                        .buttonStyle(.plain)
                    }
                    ForEach(todos) { t in
                        Button { todoDraft = TodoDraft(editing: t) } label: {
                            HStack(spacing: 4) {
                                Image(systemName: t.done ? "checkmark.circle.fill" : "circle")
                                    .font(.caption2)
                                    .foregroundStyle(t.done ? .green : .purple)
                                Text(t.title)
                                    .font(.caption2)
                                    .strikethrough(t.done)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.purple.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(4)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .topLeading)
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.secondary.opacity(0.16)).frame(width: 0.5)
                }
            }
        }
        .background(Color.secondary.opacity(0.03))
    }

    // MARK: - Time Gutter & Day Columns

    private var timeGutter: some View {
        ZStack(alignment: .topTrailing) {
            ForEach(1..<24, id: \.self) { hour in
                Text(hourLabel(hour))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .padding(.trailing, 8)
                    .offset(y: CGFloat(hour) * hourHeight - 7)
            }
        }
        .frame(width: gutterWidth, height: 24 * hourHeight, alignment: .topTrailing)
    }

    private func dayColumn(_ day: Date, events: [CalEvent]) -> some View {
        let cal = Calendar.current
        let isToday = cal.isDateInToday(day)
        let isWeekend = cal.isDateInWeekend(day)
        let past = day < cal.startOfDay(for: now)
        let targeted = dropDay == day
        let placed = layoutEvents(events, on: day)

        return GeometryReader { geo in
            let colW = max(1, geo.size.width - 6)
            ZStack(alignment: .topLeading) {
                // Background tint
                if targeted {
                    Color.accentColor.opacity(0.08)
                } else if isToday {
                    Color.accentColor.opacity(0.03)
                } else if isWeekend {
                    Color.secondary.opacity(0.03)
                }

                // Hour lines + tap targets to create event at that hour
                VStack(spacing: 0) {
                    ForEach(0..<24, id: \.self) { hour in
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                            .frame(height: hourHeight)
                            .overlay(alignment: .top) {
                                Rectangle().fill(Color.secondary.opacity(0.14)).frame(height: 0.5)
                            }
                            .overlay(alignment: .center) {
                                Rectangle().fill(Color.secondary.opacity(0.06)).frame(height: 0.5)
                            }
                            .onTapGesture(count: 2) {
                                creatingAt = cal.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day
                            }
                    }
                }

                // Placed timed events
                ForEach(placed, id: \.event.id) { item in
                    let w = colW / CGFloat(item.columns)
                    let x = 3 + CGFloat(item.column) * w
                    weekEventBlock(item.event)
                        .frame(width: max(20, w - 3), height: max(20, item.height - 2), alignment: .topLeading)
                        .offset(x: x, y: item.top + 1)
                }

                // Current time red line on today
                if isToday {
                    let mins = CGFloat(cal.component(.hour, from: now) * 60 + cal.component(.minute, from: now))
                    let y = (mins / 60.0) * hourHeight
                    HStack(spacing: 0) {
                        Circle().fill(Color.red).frame(width: 7, height: 7).offset(x: -3.5)
                        Rectangle().fill(Color.red).frame(height: 1.5)
                    }
                    .offset(y: y - 3.5)
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .leading) {
                Rectangle().fill(Color.secondary.opacity(0.18)).frame(width: 0.5)
            }
        }
        .frame(height: 24 * hourHeight)
        .dropDestination(for: String.self) { ids, _ in
            guard !past, let id = ids.first, let t = model.todo(id: id) else { return false }
            blockRequest = BlockRequest(todo: t, day: day)
            return true
        } isTargeted: { on in
            if on && !past { dropDay = day } else if dropDay == day { dropDay = nil }
        }
    }

    private func weekEventBlock(_ ev: CalEvent) -> some View {
        let tint = Color(hex: ev.calendarColor)
        let done = model.isCompleted(ev)
        return VStack(alignment: .leading, spacing: 1) {
            Text(ev.title)
                .font(.caption.weight(.semibold))
                .strikethrough(done)
                .lineLimit(2)
            Text(ev.start.formatted(date: .omitted, time: .shortened))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if !ev.location.isEmpty {
                Text(ev.location)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(tint.opacity(done ? 0.10 : 0.22), in: RoundedRectangle(cornerRadius: 6))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(tint).frame(width: 3)
        }
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(tint.opacity(0.35), lineWidth: 0.5))
        .opacity(done ? 0.6 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 6))
        .onTapGesture { editing = ev }
        .contextMenu {
            if let conf = ConferenceDetector.detect(event: ev).first {
                Button { NSWorkspace.shared.open(conf.joinURL) } label: {
                    Label("Join \(conf.platform.rawValue)", systemImage: conf.platform.icon)
                }
                Divider()
            }
            Button("Edit…") { editing = ev }
            Button("Add a to-do for this") {
                var d = TodoDraft(title: "Prepare for \(ev.title)")
                d.due = ev.start
                todoDraft = d
            }
            Divider()
            Button("Delete event", role: .destructive) { Task { await model.deleteEvent(ev) } }
        }
    }

    // MARK: - Filtering & Overlap Layout

    private func allDayEvents(on day: Date, from events: [CalEvent]) -> [CalEvent] {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        return events.filter { $0.allDay && $0.start < dayEnd && $0.end > dayStart }
            .sorted { $0.title < $1.title }
    }

    private func timedEvents(on day: Date, from events: [CalEvent]) -> [CalEvent] {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
        return events.filter { !$0.allDay && $0.start < dayEnd && $0.end > dayStart }
            .sorted { a, b in a.start != b.start ? a.start < b.start : a.end > b.end }
    }

    private func dueTodos(on day: Date) -> [TodoItem] {
        let cal = Calendar.current
        return model.liveTodos.filter { t in
            guard let d = t.dueDate else { return false }
            return cal.isDate(d, inSameDayAs: day)
        }
    }

    private struct PlacedEvent {
        let event: CalEvent
        let top: CGFloat
        let height: CGFloat
        var column: Int
        var columns: Int
    }

    private func layoutEvents(_ events: [CalEvent], on day: Date) -> [PlacedEvent] {
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: day)
        let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart

        // Group overlapping clusters and pack into side-by-side columns.
        var clusters: [[CalEvent]] = []
        var currentCluster: [CalEvent] = []
        var clusterEnd = Date.distantPast

        for ev in events {
            let s = max(ev.start, dayStart)
            let e = min(max(ev.end, s.addingTimeInterval(900)), dayEnd)
            if currentCluster.isEmpty || s < clusterEnd {
                currentCluster.append(ev)
                clusterEnd = max(clusterEnd, e)
            } else {
                clusters.append(currentCluster)
                currentCluster = [ev]
                clusterEnd = e
            }
        }
        if !currentCluster.isEmpty { clusters.append(currentCluster) }

        var result: [PlacedEvent] = []
        for cluster in clusters {
            var colEnds: [Date] = []
            var assigned: [(CalEvent, Int)] = []
            for ev in cluster {
                let s = max(ev.start, dayStart)
                let e = min(max(ev.end, s.addingTimeInterval(900)), dayEnd)
                if let col = colEnds.firstIndex(where: { $0 <= s }) {
                    colEnds[col] = e
                    assigned.append((ev, col))
                } else {
                    colEnds.append(e)
                    assigned.append((ev, colEnds.count - 1))
                }
            }
            let totalCols = max(1, colEnds.count)
            for (ev, col) in assigned {
                let s = max(ev.start, dayStart)
                let e = min(max(ev.end, s.addingTimeInterval(1500)), dayEnd)
                let startMins = s.timeIntervalSince(dayStart) / 60.0
                let durMins = max(25.0, e.timeIntervalSince(s) / 60.0)
                result.append(PlacedEvent(
                    event: ev,
                    top: CGFloat(startMins / 60.0) * hourHeight,
                    height: CGFloat(durMins / 60.0) * hourHeight,
                    column: col,
                    columns: totalCols
                ))
            }
        }
        return result
    }

    private func hourLabel(_ hour: Int) -> String {
        if hour == 12 { return "12 PM" }
        return hour < 12 ? "\(hour) AM" : "\(hour - 12) PM"
    }
}
