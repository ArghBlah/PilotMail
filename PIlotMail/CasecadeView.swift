import SwiftUI

enum AllDayStyle: String, CaseIterable, Identifiable {
    case full = "Full rows", compact = "Compact", hidden = "Hidden"
    var id: String { rawValue }
}
enum CalendarStyle: String, CaseIterable, Identifiable {
    case list = "List", week = "Week", month = "Month"
    var id: String { rawValue }
}
enum CascadeColor: String, CaseIterable, Identifiable {
    case bar = "Side bar", tint = "Tinted row", corner = "Corner square"
    var id: String { rawValue }
}

/// One row in the cascade: a calendar event, a to-do's due date, or a to-do's reminder.
struct CascadeEntry: Identifiable {
    enum Kind {
        case event(CalEvent)
        case due(TodoItem)
        case reminder(TodoItem)
    }
    let id: String
    let start: Date
    let end: Date
    let allDay: Bool
    let kind: Kind
}

/// One continuous, scrollable list of everything coming up, soonest first, across every calendar,
/// with your to-dos' due dates and reminders mixed in.
struct CascadeView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("allDayStyle") private var allDayStyle: AllDayStyle = .compact
    @AppStorage("cascadeColor") private var colorStyle: CascadeColor = .bar
    @AppStorage("keepFinished") private var keepFinished = true
    @AppStorage("cascadeShowDue") private var showDue = true
    @AppStorage("cascadeShowReminders") private var showReminders = true
    @State private var editing: CalEvent?
    @State private var creating = false
    @State private var showCalendars = false
    @State private var todoDraft: TodoDraft?
    @State private var routineDraft: Routine?
    @State private var now = Date()
    @AppStorage("cascadePlanPanel") private var showPlan = true
    @State private var width: CGFloat = 1000
    @State private var blockRequest: BlockRequest?
    @State private var dropDay: Date?
    @AppStorage("calendarStyle") private var style: CalendarStyle = .list
    @State private var showRoutinesPopover = false
    @State private var showFitPopover = false
    @State private var showAvailability = false

    /// The to-do panel only appears when there's room for it beside the calendar.
    private var planFits: Bool { width >= 760 }

    var body: some View {
        let list = entries(now: now)
        let passed = passedItems(now: now)
        VStack(spacing: 0) {
            controls
            calendarPulseRail
            Divider()
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !RoutineStore.shared.lastAutoMoved.isEmpty {
                        AutoMovedBanner()
                            .padding(.horizontal, 16).padding(.vertical, 8)
                            .background(Color.purple.opacity(0.06))
                        Divider()
                    }
                    if style == .month {
                        MonthCalendarView(compact: width - (showPlan && planFits ? 260 : 0) < 900, blockRequest: $blockRequest)
                    } else if style == .week {
                        WeekCalendarView(blockRequest: $blockRequest)
                    } else {
                        // Things whose time has passed but that you haven't dealt with collect here, above the list,
                        // instead of scrolling away.
                        if !passed.isEmpty { PassedTray(items: passed, now: now, edit: { editing = $0 }, editTodo: { todoDraft = TodoDraft(editing: $0) }) }
                        ScrollViewReader { proxy in
                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    // Grouped by day under clear headings. "Today" is always there, with the
                                    // red now-line at the right spot in it, even when today has nothing else.
                                    ForEach(days(list, now: now), id: \.day) { group in
                                        dayGroup(group)
                                    }
                                }
                                .padding(16)
                            }
                            .themedBackground()
                            .onAppear { proxy.scrollTo("today", anchor: .top) }
                            .pilotFeedbackWhenSet(dropDay)     // a light tap as a dragged to-do reaches each day
                        }
                    }
                }
                if showPlan && planFits {
                    Divider()
                    PlanPanel(request: $blockRequest).frame(width: 260)
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // Update countdowns every 30 seconds. Stops by itself when you leave this view.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30), tolerance: .seconds(5))
                now = Date()
            }
        }
        .sheet(item: $editing) { EventEditor(event: $0) }
        .sheet(isPresented: $creating) { EventEditor(event: nil) }
        // (7.7) ⌘N on the Calendar page.
        .onChange(of: model.newEventRequest, initial: true) {
            guard model.newEventRequest else { return }
            model.newEventRequest = false
            creating = true
        }
        .sheet(item: $todoDraft) { TodoEditor(draft: $0) }
        .sheet(item: $routineDraft) { RoutineEditor(routine: $0) }
        .sheet(item: $blockRequest) { BlockTimeSheet(todo: $0.todo, day: $0.day, model: model) }
        .sheet(isPresented: $showAvailability) { AvailabilitySheet() }
    }

    /// One day: its heading and rows. Today and later days take a dropped to-do and block time for it.
    private func dayGroup(_ group: (day: Date, items: [CascadeEntry])) -> some View {
        let cal = Calendar.current
        let isToday = cal.isDateInToday(group.day)
        let past = group.day < cal.startOfDay(for: now)
        let targeted = dropDay == group.day
        return VStack(alignment: .leading, spacing: 4) {
            DayHeader(day: group.day, now: now)
                .id(isToday ? "today" : "d\(group.day.timeIntervalSince1970)")
            ForEach(Array(group.items.enumerated()), id: \.element.id) { i, entry in
                if isToday && showNowLine(before: i, in: group.items, now: now) { NowLine(now: now).id("now") }
                row(entry, firstOfDay: false)
            }
            if isToday && !group.items.contains(where: { !$0.allDay && $0.end > now }) {
                NowLine(now: now).id("now")
                if group.items.isEmpty {
                    Text("Nothing else on your calendar today")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.leading, 102).padding(.bottom, 6)
                }
            }
            if targeted {
                Label("Drop to block time on \(isToday ? "today" : group.day.formatted(.dateTime.weekday(.wide)))",
                      systemImage: "calendar.badge.plus")
                    .font(.callout.bold()).foregroundStyle(Color.accentColor)
                    .padding(.leading, 102).padding(.vertical, 4)
            }
        }
        .padding(.horizontal, targeted ? 6 : 0).padding(.bottom, targeted ? 6 : 0)
        .background {
            if targeted { RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.08)) }
        }
        .overlay {
            if targeted { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 1.5, dash: [6, 4])) }
        }
        .dropDestination(for: String.self) { ids, _ in
            guard !past, let id = ids.first, let t = model.todo(id: id) else { return false }
            blockRequest = BlockRequest(todo: t, day: group.day)
            return true
        } isTargeted: { on in
            if on && !past { dropDay = group.day } else if dropDay == group.day { dropDay = nil }
        }
    }

    @ViewBuilder
    private func row(_ entry: CascadeEntry, firstOfDay: Bool) -> some View {
        switch entry.kind {
        case .event(let ev):
            CascadeRow(event: ev, now: now, firstOfDay: firstOfDay,
                       compact: ev.allDay && allDayStyle == .compact, colorStyle: colorStyle)
                .onTapGesture { editing = ev }
                .contextMenu {
                    if let conf = ConferenceDetector.detect(event: ev).first {
                        Button {
                            NSWorkspace.shared.open(conf.joinURL)
                        } label: {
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
                    if let link = ev.htmlLink, let url = URL(string: link) { Link("Open in Google Calendar", destination: url) }
                    Divider()
                    if ev.seriesKey != nil {
                        Button("Move to Routines (it repeats)") { RoutineStore.shared.makeRoutine(from: ev, model: model) }
                    } else {
                        Button("Make a Routine Like This…") { routineDraft = RoutineStore.shared.draft(from: ev) }
                    }
                    Divider()
                    Button("Delete event", role: .destructive) { Task { await model.deleteEvent(ev) } }
                    if ev.seriesID != nil {
                        Button("Delete All Repeats of This Event", role: .destructive) { Task { await model.deleteSeries(ev) } }
                    }
                }
        case .due(let t):
            CascadeTodoRow(todo: t, date: entry.start, isReminder: false, now: now, firstOfDay: firstOfDay) {
                todoDraft = TodoDraft(editing: t)
            }
        case .reminder(let t):
            CascadeTodoRow(todo: t, date: entry.start, isReminder: true, now: now, firstOfDay: firstOfDay) {
                todoDraft = TodoDraft(editing: t)
            }
        }
    }

    /// Sleek horizontal Liquid Glass rail replacing the stacked Routines & Day Fit strips.
    @ViewBuilder private var calendarPulseRail: some View {
        let store = RoutineStore.shared
        let todayRoutines = store.occurrences(on: Date(), model: model)
        let fit = style == .list ? model.dayFit(Date()) : nil
        let showFit = fit != nil && (fit!.planned > 0 || fit!.unestimated > 0)
        if !todayRoutines.isEmpty || showFit {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if !todayRoutines.isEmpty {
                        let habits = todayRoutines.filter { $0.routine.kind == .habit }
                        let doneCount = habits.filter { store.isDone($0.routine, on: Date()) }.count
                        let label = habits.isEmpty
                            ? "\(todayRoutines.count) routine\(todayRoutines.count == 1 ? "" : "s")"
                            : "\(doneCount)/\(habits.count) routines"
                        Button { showRoutinesPopover.toggle() } label: {
                            PilotPulsePill(icon: "repeat.circle.fill", text: label, tint: .purple, active: !habits.isEmpty && doneCount == habits.count)
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showRoutinesPopover, arrowEdge: .bottom) {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Label("Today's routines", systemImage: "repeat.circle.fill")
                                        .font(.headline).foregroundStyle(.purple)
                                    Spacer()
                                    Button("All routines") {
                                        showRoutinesPopover = false
                                        store.showPage = true
                                    }
                                    .buttonStyle(.link).font(.caption)
                                }
                                WrapLayout(spacing: 6) {
                                    ForEach(todayRoutines) { o in
                                        RoutineChip(occurrence: o) {
                                            showRoutinesPopover = false
                                            routineDraft = o.routine
                                        }
                                    }
                                }
                            }
                            .padding(14)
                            .frame(width: 340, alignment: .leading)
                        }
                    }
                    if let fit, showFit {
                        let fits = fit.over <= 0
                        let text = fit.planned > 0
                            ? (fits ? "~\(estimateText(fit.planned)) fits" : "~\(estimateText(fit.over)) over today")
                            : "\(fit.unestimated) unestimated"
                        Button { showFitPopover.toggle() } label: {
                            PilotPulsePill(icon: fits ? "checkmark.circle" : "scalemass", text: text, tint: fits ? .green : .orange, active: !fits)
                        }
                        .buttonStyle(.plain)
                        .popover(isPresented: $showFitPopover, arrowEdge: .bottom) {
                            DayFitBanner()
                                .frame(width: 360)
                        }
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 10)
            }
        }
    }

    private var controls: some View {
        @Bindable var model = model
        return HStack(spacing: 10) {
            Text(style == .list ? "Cascade" : (style == .week ? "Week" : "Month")).font(.title2.bold())
            PilotSegments(selection: $style, options: [(CalendarStyle.list, "List"), (CalendarStyle.week, "Week"), (CalendarStyle.month, "Month")])
                .fixedSize()
                .help("List: everything coming up, in order. Week: 5- or 7-day vertical columns. Month: a traditional calendar.")
            Picker("Look ahead", selection: $model.cascadeMonths) {
                ForEach([1, 2, 3, 6, 12], id: \.self) { Text("\($0) mo").tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .help("How far ahead to load events")
            .onChange(of: model.cascadeMonths) { Task { await model.refresh() } }
            Menu {
                Toggle("To-do due dates", isOn: $showDue)
                Toggle("To-do reminders", isOn: $showReminders)
                Toggle("Today's finished events (dimmed)", isOn: $keepFinished)
                Divider()
                Picker("All-day events", selection: $allDayStyle) { ForEach(AllDayStyle.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Event color", selection: $colorStyle) { ForEach(CascadeColor.allCases) { Text($0.rawValue).tag($0) } }
            } label: {
                Label("View", systemImage: "eye")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            Spacer()
            if planFits {
                PilotQuietActionButton(title: "To-dos", icon: "sidebar.right", tint: .accentColor, showLabel: true) {
                    withPilotAnimation { showPlan.toggle() }
                }
                .help("Show your to-dos beside the calendar, to drag onto a day")
            }
            PilotQuietActionButton(title: "Availability", icon: "calendar.badge.clock", tint: .accentColor, showLabel: true) {
                showAvailability = true
            }
            .help("Find and share your free meeting times over the next 5 business days")
            PilotQuietActionButton(title: "Calendars", icon: "line.3.horizontal.decrease.circle", tint: .accentColor, showLabel: true) {
                showCalendars.toggle()
            }
            .popover(isPresented: $showCalendars) { CalendarToggles().padding().frame(width: 320) }
            Button { creating = true } label: { Label("New event", systemImage: "plus") }
                .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                .controlSize(.small)
                .keyboardShortcut("e", modifiers: [.command, .shift])
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private func entries(now: Date) -> [CascadeEntry] {
        let startOfToday = Calendar.current.startOfDay(for: now)
        let horizon = Calendar.current.date(byAdding: .month, value: model.cascadeMonths, to: startOfToday) ?? now
        var included = Set(model.includedAccounts.map(\.email))
        if model.useAppleCalendar { included.insert(AppleCalendar.accountKey) }
        var out: [CascadeEntry] = model.events.compactMap { ev in
            // Routines live in their own strip, not in the calendar flow.
            guard included.contains(ev.account), !model.isCleared(ev), !RoutineStore.shared.isRoutine(ev), ev.start <= horizon else { return nil }
            if ev.allDay && allDayStyle == .hidden { return nil }
            // Passed and not ticked off: shown in the tray at the top instead.
            if isPassed(ev, now: now) { return nil }
            // Ticked-off events stay (crossed out) until you clear them.
            let keep = ev.end > now || model.isCompleted(ev) || (keepFinished && ev.end >= startOfToday && !ev.allDay)
            return keep ? CascadeEntry(id: "e|\(ev.id)", start: ev.start, end: ev.end, allDay: ev.allDay, kind: .event(ev)) : nil
        }
        for t in model.liveTodos {
            if t.done {
                // Finished to-dos show once, crossed out, until you clear them.
                if showDue, let d = t.dueDate {
                    out.append(CascadeEntry(id: "d|\(t.id)", start: d, end: d, allDay: false, kind: .due(t)))
                } else if showReminders, let r = t.remindAt {
                    out.append(CascadeEntry(id: "r|\(t.id)", start: r, end: r, allDay: false, kind: .reminder(t)))
                }
                continue
            }
            // Overdue to-dos wait in the tray at the top; upcoming ones flow in the list.
            if showDue, let d = t.dueDate, d <= horizon, d > now {
                out.append(CascadeEntry(id: "d|\(t.id)", start: d, end: d, allDay: false, kind: .due(t)))
            }
            // Reminders show until their time has passed.
            if showReminders, let r = t.remindAt, r > now, r <= horizon {
                out.append(CascadeEntry(id: "r|\(t.id)", start: r, end: r, allDay: false, kind: .reminder(t)))
            }
        }
        return out.sorted { $0.start < $1.start }
    }

    /// Entries grouped by day, with today always included.
    private func days(_ list: [CascadeEntry], now: Date) -> [(day: Date, items: [CascadeEntry])] {
        let cal = Calendar.current
        var groups: [Date: [CascadeEntry]] = [:]
        for e in list { groups[cal.startOfDay(for: e.start), default: []].append(e) }
        let today = cal.startOfDay(for: now)
        if groups[today] == nil { groups[today] = [] }
        return groups.keys.sorted().map { (day: $0, items: groups[$0]!) }
    }


    // MARK: Passed, not dealt with

    /// An event from today whose time is over and that you haven't ticked off or let go of.
    private func isPassed(_ ev: CalEvent, now: Date) -> Bool {
        !ev.allDay && ev.end <= now && ev.start >= Calendar.current.startOfDay(for: now)
            && !model.isCompleted(ev) && !PassedStore.shared.isDismissed("e|\(ev.id)")
    }

    /// What goes in the tray at the top: today's passed events, and overdue to-dos (until done or given a new date).
    private func passedItems(now: Date) -> [CascadeEntry] {
        var included = Set(model.includedAccounts.map(\.email))
        if model.useAppleCalendar { included.insert(AppleCalendar.accountKey) }
        var out: [CascadeEntry] = model.events.compactMap { ev in
            guard included.contains(ev.account), !model.isCleared(ev), !RoutineStore.shared.isRoutine(ev), isPassed(ev, now: now) else { return nil }
            return CascadeEntry(id: "e|\(ev.id)", start: ev.start, end: ev.end, allDay: false, kind: .event(ev))
        }
        if showDue {
            for t in model.liveTodos where !t.done {
                if let d = t.dueDate, d <= now {
                    out.append(CascadeEntry(id: "d|\(t.id)", start: d, end: d, allDay: false, kind: .due(t)))
                }
            }
        }
        // Oldest first, so the newest one lands at the bottom, nearest the list.
        return out.sorted { $0.end < $1.end }
    }
    private func showNowLine(before i: Int, in list: [CascadeEntry], now: Date) -> Bool {
        let e = list[i]
        guard !e.allDay, e.end > now else { return false }
        // First timed entry that hasn't finished yet.
        return !list[..<i].contains { !$0.allDay && $0.end > now }
    }
}

/// A to-do in the cascade. Due dates look like a checklist item; reminders get a dashed purple outline and a bell.
struct CascadeTodoRow: View {
    @Environment(AppModel.self) private var model
    let todo: TodoItem
    let date: Date
    let isReminder: Bool
    let now: Date
    let firstOfDay: Bool
    let edit: () -> Void

    var body: some View {
        let done = todo.done
        let overdue = !isReminder && date < now && !done
        let color: Color = done ? .secondary : (isReminder ? .purple : (overdue ? .red : .orange))
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .trailing, spacing: 0) {
                if firstOfDay { Text(dayLabel).font(.caption.bold()) }
                Text(date.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 92, alignment: .trailing)

            HStack(alignment: .top, spacing: 8) {
                Button { model.toggleDone(todo) } label: {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.title3)
                        .foregroundStyle(done ? Color.green : color)
                }
                .buttonStyle(.plain)
                .help(done ? "Mark not done" : "Mark done")

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: isReminder ? "bell.fill" : "flag.fill").foregroundStyle(color).font(.caption)
                        Text(done ? "Done" : (isReminder ? "Reminder" : (overdue ? "Overdue" : "Due")))
                            .font(.caption.bold()).foregroundStyle(color)
                        PriorityBadge(priority: todo.priority)
                        Text(todo.title).lineLimit(2).strikethrough(done)
                        Spacer()
                        if !done { Text(relative).font(.caption).foregroundStyle(overdue ? .red : .secondary) }
                    }
                    HStack(spacing: 4) {
                        if let p = model.project(todo.projectID) {
                            Chip(text: p.name, color: Color(hex: p.colorHex), icon: "folder.fill")
                        }
                        ForEach(todo.tagIDs, id: \.self) { id in
                            if let t = model.tag(id) { Chip(text: t.name, color: Color(hex: t.colorHex), icon: "tag.fill") }
                        }
                        if !todo.conversationTitle.isEmpty {
                            Button { model.open(todo) } label: {
                                Label(todo.conversationTitle, systemImage: "envelope").font(.caption).lineLimit(1)
                            }
                            .buttonStyle(.link)
                        }
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(color.opacity(isReminder ? 0.08 : 0.06), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(color.opacity(0.7), style: isReminder ? StrokeStyle(lineWidth: 1.5, dash: [5, 4]) : StrokeStyle(lineWidth: 1))
            }
            .opacity(done ? 0.5 : 1)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: edit)
        .contextMenu {
            Button("Edit…", action: edit)
            Button(done ? "Mark not done" : "Mark done") { model.toggleDone(todo) }
            if !todo.conversationTitle.isEmpty { Button("Open conversation") { model.open(todo) } }
        }
    }

    private var dayLabel: String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInTomorrow(date) { return "Tomorrow" }
        if date < now { return "Earlier" }
        return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    private var relative: String {
        let mins = Int(date.timeIntervalSince(now) / 60)
        if mins < 0 {
            let late = -mins
            if late < 60 { return "\(late) min late" }
            if late < 60 * 24 { return "\(late / 60) h late" }
            return "\(late / (60 * 24)) days late"
        }
        if mins < 60 { return "in \(mins) min" }
        if mins < 60 * 24 { return "in \(mins / 60) h \(mins % 60) m" }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: now),
                                                   to: Calendar.current.startOfDay(for: date)).day ?? 0
        return days == 1 ? "tomorrow" : "in \(days) days"
    }
}

/// "Today · Monday, November 23", "Tomorrow · Tuesday, November 24", "Saturday, November 28".
struct DayHeader: View {
    let day: Date
    let now: Date
    var body: some View {
        let cal = Calendar.current
        let date = day.formatted(.dateTime.weekday(.wide).month(.wide).day())
        let label = cal.isDateInToday(day) ? "Today" : cal.isDateInTomorrow(day) ? "Tomorrow"
            : cal.isDateInYesterday(day) ? "Yesterday" : nil
        let past = day < cal.startOfDay(for: now)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let label {
                Text(label).font(.title3.bold()).foregroundStyle(cal.isDateInToday(day) ? Color.accentColor : .primary)
                Text(date).font(.callout).foregroundStyle(.secondary)
            } else {
                Text(date).font(.headline)
            }
            if past { Text("earlier").font(.caption).foregroundStyle(.secondary) }
            VStack { Divider() }
        }
        .padding(.top, 12).padding(.bottom, 2)
    }
}

struct NowLine: View {
    let now: Date
    var body: some View {
        HStack(spacing: 6) {
            Text(now.formatted(date: .omitted, time: .shortened)).font(.caption.bold()).foregroundStyle(.red)
                .frame(width: 92, alignment: .trailing)
            Circle().fill(.red).frame(width: 8, height: 8)
            Rectangle().fill(.red).frame(height: 1.5)
        }
        .padding(.vertical, 4)
    }
}

struct CascadeRow: View {
    @Environment(AppModel.self) private var model
    let event: CalEvent
    let now: Date
    let firstOfDay: Bool
    let compact: Bool
    let colorStyle: CascadeColor

    var body: some View {
        let color = Color(hex: event.calendarColor)
        let done = model.isCompleted(event)
        let happening = !event.allDay && event.start <= now && event.end > now && !done
        let finished = event.end <= now
        HStack(alignment: .top, spacing: 10) {
            // Date column (bold on the first event of each day)
            VStack(alignment: .trailing, spacing: 0) {
                if firstOfDay {
                    Text(dayLabel).font(.caption.bold())
                }
                if !event.allDay {
                    Text(event.start.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(width: 92, alignment: .trailing)

            HStack(alignment: .top, spacing: 8) {
                // Tick off any event, even plain calendar items. Only saved on this Mac.
                Button { model.toggleCompleted(event) } label: {
                    Image(systemName: done ? "checkmark.square.fill" : "square")
                        .font(compact ? .body : .title3)
                        .foregroundStyle(done ? Color.green : .secondary)
                }
                .buttonStyle(.plain)
                .help(done ? "Mark not done" : "Mark done")
                if colorStyle == .bar {
                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 4)
                }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(event.title).font(compact ? .callout : .body.weight(.medium)).lineLimit(1)
                            .strikethrough(done)
                        if event.allDay { Text("all day").font(.caption2).foregroundStyle(.secondary) }
                        if event.account == AppleCalendar.accountKey {
                            Image(systemName: "apple.logo").font(.caption2).foregroundStyle(.secondary).help("Apple Calendar")
                        }
                        if let mapLink = PilotMapBridge.shared.backLink(forEventID: event.id, seriesKey: event.seriesKey) {
                            Button {
                                PilotMapBridge.shared.openBackLink(mapLink)
                            } label: {
                                Chip(text: mapLink.mapTitle, color: .indigo, icon: "point.3.connected.trianglepath.dotted")
                            }
                            .buttonStyle(.plain)
                            .help("Open “\(mapLink.topicTitle)” in PilotMap")
                        }
                        Spacer()
                        if !done && !finished, let conf = ConferenceDetector.detect(event: event).first {
                            Button {
                                NSWorkspace.shared.open(conf.joinURL)
                            } label: {
                                Label("Join", systemImage: "video.fill")
                                    .font(.caption.weight(.semibold))
                            }
                            .pilotGlassButtons(prominent: happening, classic: happening ? .borderedProminent : .bordered)
                            .controlSize(.mini)
                            .help("Join \(conf.platform.rawValue)")
                        }
                        Text(done ? "done" : relative).font(.caption).foregroundStyle(happening ? .red : .secondary)
                    }
                    if !compact {
                        HStack(spacing: 8) {
                            if !event.allDay {
                                Text("\(event.start.formatted(date: .omitted, time: .shortened)) – \(event.end.formatted(date: .omitted, time: .shortened))")
                            }
                            if !event.location.isEmpty { Label(event.location, systemImage: "mappin").lineLimit(1) }
                            if let trip = TravelPlanner.shared.plan(for: event), !done { LeaveLabel(plan: trip).lineLimit(1) }   // (6.2)
                            Text(event.calendarName).foregroundStyle(color)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if colorStyle == .corner {
                    RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 10)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, compact ? 4 : 8)
            .background {
                RoundedRectangle(cornerRadius: 10)
                    .fill(colorStyle == .tint ? color.opacity(0.11) : Color(nsColor: .controlBackgroundColor))
            }
            .overlay {
                if happening {
                    HappeningBand(color: color)
                } else {
                    RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.06))
                }
            }
            .opacity(done ? 0.5 : (finished ? 0.45 : 1))
        }
        .contentShape(Rectangle())
    }

    private var dayLabel: String {
        let cal = Calendar.current
        if cal.isDateInToday(event.start) { return "Today" }
        if cal.isDateInTomorrow(event.start) { return "Tomorrow" }
        return event.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
    }

    /// "in 25 min", "now · 10 min left", "in 3 days" — helps with time blindness.
    private var relative: String {
        if event.end <= now { return "finished" }
        if event.start <= now {
            let left = Int(event.end.timeIntervalSince(now) / 60)
            return event.allDay ? "today" : "now · \(left) min left"
        }
        let mins = Int(event.start.timeIntervalSince(now) / 60)
        if mins < 60 { return "in \(mins) min" }
        if mins < 60 * 24 { return "in \(mins / 60) h \(mins % 60) m" }
        let days = Calendar.current.dateComponents([.day], from: Calendar.current.startOfDay(for: now),
                                                   to: Calendar.current.startOfDay(for: event.start)).day ?? 0
        return days == 1 ? "tomorrow" : "in \(days) days"
    }
}

/// The animated glow on whatever is happening right now.
/// (8.5) Drawn by macOS's own animation system, which is smooth and much cheaper than redrawing the row
/// 15 times a second as before. It rests (a still glow) when Pilot Mail is in the background or Reduce Motion is on.
struct HappeningBand: View {
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activity = AppActivity.shared
    @State private var sweep = false

    private var moving: Bool { !reduceMotion && activity.isActive }

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            RoundedRectangle(cornerRadius: 8)
                .stroke(color, lineWidth: 2)
                .background(alignment: .leading) {
                    LinearGradient(colors: [.clear, color.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: w / 3)
                        .offset(x: sweep ? w : -w / 3)
                        .opacity(moving ? 1 : 0)
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .allowsHitTesting(false)
        .onAppear(perform: restart)
        .onChange(of: moving) { restart() }
    }

    /// Starts the sweep from the left, or stops it.
    private func restart() {
        var still = Transaction()
        still.disablesAnimations = true
        withTransaction(still) { sweep = false }
        guard moving else { return }
        DispatchQueue.main.async {
            withAnimation(.linear(duration: 2.4).repeatForever(autoreverses: false)) { sweep = true }
        }
    }
}

/// Per-calendar show/hide switches (also in Settings).
/// Per-calendar show/hide switches (also in Settings), plus the Apple Calendar connection.
struct CalendarToggles: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.accounts) { a in
                Text(a.email).font(.caption.bold()).foregroundStyle(.secondary)
                ForEach(model.calendars[a.email] ?? [], id: \.id) { cal in
                    toggle(key: "\(a.email)|\(cal.id)", name: cal.name, color: cal.backgroundColor ?? "#888888")
                }
            }
            Divider()
            Toggle(isOn: $model.useAppleCalendar) {
                Label("Show Apple Calendar (iCloud, Exchange and others)", systemImage: "apple.logo")
            }
            .toggleStyle(.checkbox)
            .onChange(of: model.useAppleCalendar) { Task { await model.refresh() } }
            if model.useAppleCalendar {
                if !model.appleCalendarStatus.isEmpty && model.appleCalendarStatus != "Connected" {
                    Text(model.appleCalendarStatus).font(.caption).foregroundStyle(.orange)
                }
                ForEach(model.appleCalendars) { cal in
                    toggle(key: "\(AppleCalendar.accountKey)|\(cal.id)", name: "\(cal.title)  ·  \(cal.source)", color: cal.colorHex)
                }
                if model.appleCalendars.contains(where: { $0.source.lowercased().contains("google") }) {
                    Text("Google calendars that also appear in Apple Calendar start hidden here so nothing shows twice.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func toggle(key: String, name: String, color: String) -> some View {
        Toggle(isOn: Binding(
            get: { !model.hiddenCalendars.contains(key) },
            set: { show in
                if show { model.hiddenCalendars.remove(key) } else { model.hiddenCalendars.insert(key) }
                Task { await model.refresh() }
            })) {
            HStack {
                Circle().fill(Color(hex: color)).frame(width: 10, height: 10)
                Text(name).lineLimit(1)
            }
        }
        .toggleStyle(.checkbox)
    }
}

// MARK: - The tray of passed, unfinished things

/// Events you let go of from the tray, without ticking them off. Saved on this Mac; old ones tidy themselves away.
@MainActor @Observable
final class PassedStore {
    static let shared = PassedStore()
    private(set) var dismissed: [String: Date]

    private init() {
        let raw = UserDefaults.standard.dictionary(forKey: "passedDismissed") as? [String: Date] ?? [:]
        dismissed = raw.filter { Date().timeIntervalSince($0.value) < 3 * 86400 }
    }

    func isDismissed(_ key: String) -> Bool { dismissed[key] != nil }

    func dismiss(_ keys: [String]) {
        for k in keys { dismissed[k] = Date() }
        UserDefaults.standard.set(dismissed, forKey: "passedDismissed")
    }
}

/// "Passed, not dealt with": sits above the list and grows as things pass, until you tick them off,
/// give them a new date, or let them go.
struct PassedTray: View {
    @Environment(AppModel.self) private var model
    let items: [CascadeEntry]
    let now: Date
    let edit: (CalEvent) -> Void
    let editTodo: (TodoItem) -> Void
    @AppStorage("passedTrayOpen") private var open = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button { withAnimation(.easeInOut(duration: 0.15)) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.caption.bold())
                            .rotationEffect(.degrees(open ? 90 : 0))
                        Image(systemName: "tray.full").foregroundStyle(.orange)
                        Text("Passed, not dealt with").font(.headline)
                        Text("\(items.count)").font(.caption.bold().monospacedDigit())
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.2)))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                let events = items.compactMap { e -> String? in if case .event = e.kind { return e.id } else { return nil } }
                if !events.isEmpty {
                    Button("Let go of the events") { PassedStore.shared.dismiss(events) }
                        .controlSize(.small)
                        .help("Clears the passed events from here without ticking them off. Overdue to-dos stay until you finish them or pick a new date.")
                }
            }
            if open {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(items) { entry in row(entry) }
                    }
                }
                .frame(maxHeight: min(CGFloat(items.count) * 44 + 4, 220))
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(Color.orange.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.18)))
        .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 4)
    }

    @ViewBuilder private func row(_ entry: CascadeEntry) -> some View {
        switch entry.kind {
        case .event(let ev):
            HStack(spacing: 8) {
                Button { model.toggleCompleted(ev) } label: { Image(systemName: "square").font(.title3).foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help("Done: tick it off")
                RoundedRectangle(cornerRadius: 2).fill(Color(hex: ev.calendarColor)).frame(width: 4, height: 22)
                VStack(alignment: .leading, spacing: 0) {
                    Text(ev.title).lineLimit(1)
                    Text("\(ev.start.formatted(date: .omitted, time: .shortened))–\(ev.end.formatted(date: .omitted, time: .shortened)) · ended \(ago(ev.end))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Let go") { PassedStore.shared.dismiss([entry.id]) }.controlSize(.small)
                    .help("Remove it from here without ticking it off")
            }
            .contentShape(Rectangle())
            .onTapGesture { edit(ev) }
        case .due(let t), .reminder(let t):
            HStack(spacing: 8) {
                Button { model.toggleDone(t) } label: { Image(systemName: "circle").font(.title3).foregroundStyle(.orange) }
                    .buttonStyle(.plain).help("Mark done")
                Image(systemName: "flag.fill").font(.caption).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 0) {
                    Text(t.title).lineLimit(1)
                    Text("was due \(entry.start.formatted(date: Calendar.current.isDateInToday(entry.start) ? .omitted : .abbreviated, time: .shortened))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Menu("New date") {
                    Button("Later today") { model.reschedule(t, to: Date().addingTimeInterval(2 * 3600)) }
                    Button("Tomorrow") { model.reschedule(t, daysFromToday: 1) }
                    Button("Next week") { model.reschedule(t, daysFromToday: 7) }
                    Divider()
                    Button("Pick a date…") { editTodo(t) }
                }
                .controlSize(.small)
                .fixedSize()
            }
            .contentShape(Rectangle())
            .onTapGesture { editTodo(t) }
        }
    }

    private func ago(_ d: Date) -> String {
        let mins = max(0, Int(now.timeIntervalSince(d) / 60))
        if mins < 1 { return "just now" }
        if mins < 60 { return "\(mins) min ago" }
        return "\(mins / 60) h \(mins % 60) m ago"
    }
}
