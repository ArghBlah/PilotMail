import SwiftUI

// MARK: - Month view: a traditional calendar
//
// The month you're looking at, large, with the previous month and the next two small beside it.
// Click a small month to bring it up big. Click a day to see everything on it; double-click to add an event.
// To-dos can be dragged onto a day (from the To-dos panel) to block time, like in the list.

struct MonthCalendarView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("cascadeShowDue") private var showDue = true
    @AppStorage("monthShowRoutines") private var showRoutines = false
    let compact: Bool                         // narrow window: small months go underneath
    @Binding var blockRequest: BlockRequest?
    @State private var month = MonthCalendarView.firstOfMonth(Date())
    @State private var selected: Date?
    @State private var editing: CalEvent?
    @State private var creatingOn: Date?
    @State private var todoDraft: TodoDraft?
    @State private var dropDay: Date?

    static func firstOfMonth(_ d: Date) -> Date {
        Calendar.current.date(from: Calendar.current.dateComponents([.year, .month], from: d)) ?? d
    }

    private func add(_ months: Int, to d: Date) -> Date { Calendar.current.date(byAdding: .month, value: months, to: d) ?? d }

    var body: some View {
        let byDay = itemsByDay()
        let layout = compact ? AnyLayout(VStackLayout(spacing: 14)) : AnyLayout(HStackLayout(alignment: .top, spacing: 18))
        ScrollView {
            layout {
                bigMonth(byDay)
                    .frame(maxWidth: .infinity)
                minis(byDay)
            }
            .padding(16)
        }
        .themedBackground()
        .pilotFeedbackWhenSet(dropDay)     // a light tap as a dragged to-do reaches each day
        .sheet(item: $editing) { EventEditor(event: $0) }
        .sheet(item: Binding(get: { creatingOn.map { DayBox(day: $0) } }, set: { creatingOn = $0?.day })) {
            EventEditor(event: nil, startAt: $0.day)
        }
        .sheet(item: $todoDraft) { TodoEditor(draft: $0) }
    }

    // MARK: The big month

    private func bigMonth(_ byDay: [Date: [MonthItem]]) -> some View {
        let cal = Calendar.current
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(month.formatted(.dateTime.month(.wide).year())).font(.title.bold())
                Spacer()
                Button { month = add(-1, to: month) } label: { Image(systemName: "chevron.left") }
                    .help("Previous month")
                Button("Today") { month = Self.firstOfMonth(Date()); selected = cal.startOfDay(for: Date()) }
                Button { month = add(1, to: month) } label: { Image(systemName: "chevron.right") }
                    .help("Next month")
                Menu {
                    Toggle("To-do due dates", isOn: $showDue)
                    Toggle("Routines", isOn: $showRoutines)
                } label: { Image(systemName: "eye") }
                    .menuStyle(.borderlessButton).fixedSize()
            }
            .controlSize(.regular)
            if !loaded(month) {
                Label("Pilot Mail loads last month and the next few. Use Refresh after changing “Look ahead” to see further.",
                      systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            weekdayHeader(font: .caption.bold())
            let days = gridDays(for: month)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 1), count: 7), spacing: 1) {
                ForEach(days, id: \.self) { day in
                    DayCell(day: day, inMonth: cal.isDate(day, equalTo: month, toGranularity: .month),
                            items: byDay[day] ?? [], selected: selected == day, targeted: dropDay == day,
                            select: { selected = day },
                            newEvent: { creatingOn = day },
                            open: open)
                        .dropDestination(for: String.self) { ids, _ in
                            guard day >= cal.startOfDay(for: Date()), let id = ids.first, let t = model.todo(id: id) else { return false }
                            blockRequest = BlockRequest(todo: t, day: day)
                            return true
                        } isTargeted: { on in
                            if on { dropDay = day } else if dropDay == day { dropDay = nil }
                        }
                }
            }
            .background(Color.secondary.opacity(0.18))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            if let s = selected {
                dayDetail(s, items: byDay[s] ?? [])
            }
        }
    }

    private func weekdayHeader(font: Font) -> some View {
        let cal = Calendar.current
        let symbols = cal.shortWeekdaySymbols
        let first = cal.firstWeekday - 1
        let ordered = Array(symbols[first...] + symbols[..<first])
        return HStack(spacing: 0) {
            ForEach(Array(ordered.enumerated()), id: \.offset) { _, s in
                Text(s).font(font).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            }
        }
    }

    /// Everything on the chosen day, under the grid.
    private func dayDetail(_ day: Date, items: [MonthItem]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(day.formatted(.dateTime.weekday(.wide).month(.wide).day())).font(.headline)
                Spacer()
                Button { creatingOn = day } label: { Label("New event", systemImage: "plus") }
                    .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                    .controlSize(.small)
                Button { selected = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
            }
            if items.isEmpty {
                Text("Nothing on this day.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach(items) { item in
                HStack(spacing: 8) {
                    Button { open(item) } label: {
                        HStack(spacing: 8) {
                            RoundedRectangle(cornerRadius: 2).fill(item.color).frame(width: 4, height: 18)
                            Text(item.timeText).font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
                            if item.isTodo { Image(systemName: "flag.fill").font(.caption).foregroundStyle(.orange) }
                            if item.repeats { Image(systemName: "repeat").font(.caption2).foregroundStyle(.secondary) }
                            Text(item.title).lineLimit(1).strikethrough(item.done)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if let ev = item.event, !item.done, let conf = ConferenceDetector.detect(event: ev).first {
                        Button {
                            NSWorkspace.shared.open(conf.joinURL)
                        } label: {
                            Label("Join", systemImage: "video.fill")
                                .font(.caption.weight(.semibold))
                        }
                        .pilotGlassButtons(classic: .bordered)
                        .controlSize(.mini)
                        .help("Join \(conf.platform.rawValue)")
                    }
                }
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.06), radius: 8, y: 2)
    }

    // MARK: The three small months

    private func minis(_ byDay: [Date: [MonthItem]]) -> some View {
        let busy = Set(byDay.filter { !$0.value.isEmpty }.keys)
        let header = weekdayHeader(font: .system(size: 9).bold())
        let layout = compact ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
        return layout {
            // Looking back: the month before, muted so it reads as "behind you".
            VStack(alignment: .leading, spacing: 4) {
                Label("Before", systemImage: "arrow.uturn.backward").font(.caption.bold()).foregroundStyle(.secondary)
                mini(add(-1, to: month), past: true, busy: busy, header: header)
            }
            // The line between what's behind and what's ahead.
            if compact {
                Divider().frame(height: 200)
            } else {
                HStack(spacing: 6) {
                    VStack { Divider() }
                    Label("Ahead", systemImage: "arrow.forward").font(.caption.bold()).foregroundStyle(Color.accentColor)
                    VStack { Divider() }
                }
                .padding(.vertical, 2)
            }
            VStack(alignment: .leading, spacing: 10) {
                if compact { Label("Ahead", systemImage: "arrow.forward").font(.caption.bold()).foregroundStyle(Color.accentColor) }
                let ahead = compact ? AnyLayout(HStackLayout(alignment: .top, spacing: 14)) : AnyLayout(VStackLayout(spacing: 16))
                ahead {
                    mini(add(1, to: month), past: false, busy: busy, header: header)
                    mini(add(2, to: month), past: false, busy: busy, header: header)
                }
            }
        }
        .frame(width: compact ? nil : 210)
    }

    private func mini<H: View>(_ m: Date, past: Bool, busy: Set<Date>, header: H) -> some View {
        MiniMonth(month: m, past: past, busy: busy, weekdayHeader: header) { day in
            month = Self.firstOfMonth(day)
            selected = day
        } openMonth: {
            month = m
        }
    }

    // MARK: Data

    private func loaded(_ m: Date) -> Bool {
        let today = Date()
        let earliest = add(-1, to: Self.firstOfMonth(today))
        let latest = add(max(model.cascadeMonths, 3), to: today)
        return m >= earliest && m <= latest
    }

    private func open(_ item: MonthItem) {
        if let ev = item.event { editing = ev }
        else if let t = item.todo { todoDraft = TodoDraft(editing: t) }
    }

    private func itemsByDay() -> [Date: [MonthItem]] {
        let cal = Calendar.current
        var included = Set(model.includedAccounts.map(\.email))
        if model.useAppleCalendar { included.insert(AppleCalendar.accountKey) }
        var out: [Date: [MonthItem]] = [:]
        for ev in model.events where included.contains(ev.account) {
            let isRoutine = RoutineStore.shared.isRoutine(ev)
            if isRoutine && !showRoutines { continue }
            // Multi-day events show on each day they cover.
            var d = cal.startOfDay(for: ev.start)
            let last = ev.allDay ? cal.date(byAdding: .second, value: -1, to: ev.end) ?? ev.end : ev.end
            var guardCount = 0
            repeat {
                out[d, default: []].append(MonthItem(event: ev, done: model.isCompleted(ev), faded: isRoutine))
                d = cal.date(byAdding: .day, value: 1, to: d) ?? last
                guardCount += 1
            } while d <= last && guardCount < 60
        }
        if showDue {
            for t in model.liveTodos {
                if let due = t.dueDate { out[cal.startOfDay(for: due), default: []].append(MonthItem(todo: t)) }
            }
        }
        for k in out.keys { out[k]?.sort { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) } }
        return out
    }

    /// Six rows of days covering the month, starting on your first weekday.
    private func gridDays(for month: Date) -> [Date] {
        let cal = Calendar.current
        let weekday = cal.component(.weekday, from: month)
        let lead = (weekday - cal.firstWeekday + 7) % 7
        let start = cal.date(byAdding: .day, value: -lead, to: month) ?? month
        return (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: start) }
    }
}

private struct DayBox: Identifiable {
    let day: Date
    var id: Date { day }
}

/// One event or to-do in the month view.
struct MonthItem: Identifiable {
    let id: String
    let title: String
    let start: Date
    let allDay: Bool
    let color: Color
    let done: Bool
    let faded: Bool
    let repeats: Bool
    var event: CalEvent?
    var todo: TodoItem?
    var isTodo: Bool { todo != nil }

    init(event ev: CalEvent, done: Bool, faded: Bool) {
        id = "e|\(ev.id)"; title = ev.title; start = ev.start; allDay = ev.allDay
        color = Color(hex: ev.calendarColor); self.done = done; self.faded = faded
        repeats = ev.seriesID != nil; event = ev
    }

    init(todo t: TodoItem) {
        id = "t|\(t.id)"; title = t.title; start = t.dueDate ?? Date(); allDay = false
        color = .orange; done = t.done; faded = false; repeats = t.repeatRule != nil; todo = t
    }

    var timeText: String { allDay ? "all day" : start.formatted(date: .omitted, time: .shortened) }
}

private struct DayCell: View {
    let day: Date
    let inMonth: Bool
    let items: [MonthItem]
    let selected: Bool
    let targeted: Bool
    let select: () -> Void
    let newEvent: () -> Void
    let open: (MonthItem) -> Void

    var body: some View {
        let cal = Calendar.current
        let today = cal.isDateInToday(day)
        let weekend = cal.isDateInWeekend(day)
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("\(cal.component(.day, from: day))")
                    .font(.callout.weight(today ? .bold : .regular))
                    .foregroundStyle(today ? .white : (inMonth ? .primary : .secondary))
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Circle().fill(today ? Color.red : .clear))
                Spacer(minLength: 0)
            }
            ForEach(items.prefix(3)) { item in
                Button { open(item) } label: {
                    HStack(spacing: 3) {
                        if item.allDay {
                            Text(item.title).lineLimit(1)
                                .padding(.horizontal, 3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(item.color.opacity(0.25), in: RoundedRectangle(cornerRadius: 3))
                        } else {
                            Image(systemName: item.isTodo ? "flag.fill" : "circle.fill")
                                .font(.system(size: 6)).foregroundStyle(item.color)
                            Text(item.title).lineLimit(1)
                            Spacer(minLength: 0)
                        }
                    }
                    .font(.caption)
                    .strikethrough(item.done)
                    .opacity(item.done || item.faded ? 0.5 : 1)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("\(item.timeText) · \(item.title)")
            }
            if items.count > 3 {
                Text("+\(items.count - 3) more").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(4)
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .topLeading)
        .background(targeted ? Color.accentColor.opacity(0.18)
                    : selected ? Color.accentColor.opacity(0.10)
                    : weekend ? Color(nsColor: .controlBackgroundColor).opacity(0.7)
                    : Color(nsColor: .controlBackgroundColor))
        .overlay { if selected { Rectangle().strokeBorder(Color.accentColor, lineWidth: 1.5) } }
        .opacity(inMonth ? 1 : 0.55)
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: newEvent)
        .onTapGesture(perform: select)
    }
}

/// A small month: day numbers, a dot under busy days, today in red. Click a day to jump to it.
private struct MiniMonth: View {
    let month: Date
    var past = false                 // the month before: drawn muted, with a dashed edge
    let busy: Set<Date>
    let weekdayHeader: AnyView
    let pick: (Date) -> Void
    let openMonth: () -> Void

    init<H: View>(month: Date, past: Bool = false, busy: Set<Date>, weekdayHeader: H, pick: @escaping (Date) -> Void, openMonth: @escaping () -> Void) {
        self.past = past
        self.month = month; self.busy = busy; self.weekdayHeader = AnyView(weekdayHeader)
        self.pick = pick; self.openMonth = openMonth
    }

    var body: some View {
        let cal = Calendar.current
        let weekday = cal.component(.weekday, from: month)
        let lead = (weekday - cal.firstWeekday + 7) % 7
        let count = cal.range(of: .day, in: .month, for: month)?.count ?? 30
        VStack(alignment: .leading, spacing: 4) {
            Button(action: openMonth) {
                Text(month.formatted(.dateTime.month(.wide).year())).font(.subheadline.bold())
                    .foregroundStyle(past ? .secondary : .primary)
            }
            .buttonStyle(.plain)
            .help("Show this month large")
            weekdayHeader
            let cells: [Date?] = Array(repeating: nil, count: lead) + (0..<count).map { cal.date(byAdding: .day, value: $0, to: month) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 7), spacing: 2) {
                ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                    if let day = cell {
                        let today = cal.isDateInToday(day)
                        Button { pick(day) } label: {
                            VStack(spacing: 1) {
                                Text("\(cal.component(.day, from: day))")
                                    .font(.subheadline.weight(today ? .bold : .regular))      // (8.0) a standard size
                                    .foregroundStyle(today ? AnyShapeStyle(.white) : past ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                                    .frame(width: 20, height: 18)
                                    .background(Circle().fill(today ? Color.red : .clear))
                                Circle().fill(busy.contains(day) ? (past ? Color.secondary : Color.accentColor) : .clear).frame(width: 3, height: 3)
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    } else {
                        Color.clear.frame(height: 22)
                    }
                }
            }
        }
        .padding(10)
        .background(past ? Color.secondary.opacity(0.07) : Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay {
            if past {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            } else {
                RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.25), lineWidth: 1)
            }
        }
        .opacity(past ? 0.85 : 1)
    }
}
