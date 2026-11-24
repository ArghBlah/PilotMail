import SwiftUI

enum AllDayStyle: String, CaseIterable, Identifiable {
    case full = "Full rows", compact = "Compact", hidden = "Hidden"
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

    var body: some View {
        let list = entries(now: now)
        VStack(spacing: 0) {
            controls
            Divider()
            TodayRoutinesStrip()
            if list.isEmpty {
                ContentUnavailableView("Nothing coming up", systemImage: "calendar",
                                       description: Text(model.accounts.isEmpty ? "Add a Google account first." : "Enjoy the free time."))
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            // Grouped by day under clear headings. "Today" is always there, with the
                            // red now-line at the right spot in it, even when today has nothing else.
                            ForEach(days(list, now: now), id: \.day) { group in
                                DayHeader(day: group.day, now: now)
                                    .id(Calendar.current.isDateInToday(group.day) ? "today" : "d\(group.day.timeIntervalSince1970)")
                                let isToday = Calendar.current.isDateInToday(group.day)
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
                            }
                        }
                        .padding(16)
                    }
                    .themedBackground()
                    .onAppear { proxy.scrollTo("today", anchor: .top) }
                }
            }
        }
        // Update countdowns every 30 seconds. Stops by itself when you leave this view.
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                now = Date()
            }
        }
        .sheet(item: $editing) { EventEditor(event: $0) }
        .sheet(isPresented: $creating) { EventEditor(event: nil) }
        .sheet(item: $todoDraft) { TodoEditor(draft: $0) }
        .sheet(item: $routineDraft) { RoutineEditor(routine: $0) }
    }

    @ViewBuilder
    private func row(_ entry: CascadeEntry, firstOfDay: Bool) -> some View {
        switch entry.kind {
        case .event(let ev):
            CascadeRow(event: ev, now: now, firstOfDay: firstOfDay,
                       compact: ev.allDay && allDayStyle == .compact, colorStyle: colorStyle)
                .onTapGesture { editing = ev }
                .contextMenu {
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

    private var controls: some View {
        @Bindable var model = model
        return HStack(spacing: 12) {
            Text("Cascade").font(.title2.bold())
            Picker("Look ahead", selection: $model.cascadeMonths) {
                ForEach([1, 2, 3, 6, 12], id: \.self) { Text("\($0) month\($0 == 1 ? "" : "s")").tag($0) }
            }
            .fixedSize()
            .onChange(of: model.cascadeMonths) { Task { await model.refresh() } }
            Menu {
                Toggle("To-do due dates", isOn: $showDue)
                Toggle("To-do reminders", isOn: $showReminders)
                Toggle("Today's finished events (dimmed)", isOn: $keepFinished)
                Divider()
                Picker("All-day events", selection: $allDayStyle) { ForEach(AllDayStyle.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Event color", selection: $colorStyle) { ForEach(CascadeColor.allCases) { Text($0.rawValue).tag($0) } }
            } label: {
                Label("Show", systemImage: "eye")
            }
            .fixedSize()
            Spacer()
            Button { showCalendars.toggle() } label: { Label("Calendars", systemImage: "line.3.horizontal.decrease.circle") }
                .popover(isPresented: $showCalendars) { CalendarToggles().padding().frame(width: 320) }
            Button { creating = true } label: { Label("New event", systemImage: "plus") }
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
            guard included.contains(ev.account), !model.isCleared(ev), !RoutineStore.shared.isRoutine(ev) else { return nil }
            if ev.allDay && allDayStyle == .hidden { return nil }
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
            // Due dates stay visible once overdue, so nothing slips away.
            if showDue, let d = t.dueDate, d <= horizon {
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
                    HStack {
                        Text(event.title).font(compact ? .callout : .body.weight(.medium)).lineLimit(1)
                            .strikethrough(done)
                        if event.allDay { Text("all day").font(.caption2).foregroundStyle(.secondary) }
                        if event.account == AppleCalendar.accountKey {
                            Image(systemName: "apple.logo").font(.caption2).foregroundStyle(.secondary).help("Apple Calendar")
                        }
                        Spacer()
                        Text(done ? "done" : relative).font(.caption).foregroundStyle(happening ? .red : .secondary)
                    }
                    if !compact {
                        HStack(spacing: 8) {
                            if !event.allDay {
                                Text("\(event.start.formatted(date: .omitted, time: .shortened)) – \(event.end.formatted(date: .omitted, time: .shortened))")
                            }
                            if !event.location.isEmpty { Label(event.location, systemImage: "mappin").lineLimit(1) }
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
                RoundedRectangle(cornerRadius: 8)
                    .fill(colorStyle == .tint ? color.opacity(0.14) : Color(nsColor: .controlBackgroundColor))
            }
            .overlay { if happening { HappeningBand(color: color) } }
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
/// Draws at about 20 frames a second for just this one row, and stops when the row scrolls off screen.
struct HappeningBand: View {
    let color: Color
    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20)) { tl in
            GeometryReader { geo in
                let w = geo.size.width
                let t = tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2.4) / 2.4
                RoundedRectangle(cornerRadius: 8)
                    .stroke(color, lineWidth: 2)
                    .background(alignment: .leading) {
                        LinearGradient(colors: [.clear, color.opacity(0.35), .clear], startPoint: .leading, endPoint: .trailing)
                            .frame(width: w / 3)
                            .offset(x: -w / 3 + t * (w + w / 3))
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
        .allowsHitTesting(false)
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
