import SwiftUI

// MARK: - Repeat picker (routines and repeating to-dos)

struct RepeatRuleEditor: View {
    @Binding var rule: RepeatRule
    private let weekdayOrder = [2, 3, 4, 5, 6, 7, 1]     // Monday first
    private var short: [String] { Calendar.current.shortWeekdaySymbols }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Repeats", selection: $rule.kind) {
                ForEach(RepeatRule.Kind.allCases) { Text($0.rawValue).tag($0) }
            }
            switch rule.kind {
            case .daily:
                EmptyView()
            case .everyNDays:
                Stepper("Every \(rule.interval) days", value: $rule.interval, in: 2...60)
                Toggle("Count from when I last did it (not the calendar)", isOn: $rule.fromLastDone)
                    .help("Good for things like shaving: if you do it a day late, the next one moves too.")
                if !rule.fromLastDone {
                    DatePicker("Starting", selection: $rule.anchor, displayedComponents: .date)
                }
            case .weekly:
                weekdayButtons
                Stepper(rule.interval == 1 ? "Every week" : "Every \(rule.interval) weeks", value: $rule.interval, in: 1...8)
                if rule.interval > 1 { DatePicker("Starting the week of", selection: $rule.anchor, displayedComponents: .date) }
            case .monthlyNth:
                HStack {
                    Text("Weeks")
                    ForEach([1, 2, 3, 4, -1], id: \.self) { n in
                        Toggle(RepeatRule.ordinal(n), isOn: member(n, of: \.ordinals)).toggleStyle(.button)
                    }
                }
                weekdayButtons
            case .monthlyDays:
                LazyVGrid(columns: Array(repeating: GridItem(.fixed(34), spacing: 4), count: 7), spacing: 4) {
                    ForEach(1...31, id: \.self) { n in
                        Toggle("\(n)", isOn: member(n, of: \.monthDays)).toggleStyle(.button).controlSize(.small)
                    }
                }
            }
            Label(rule.summary, systemImage: "repeat").font(.callout).foregroundStyle(.secondary)
            if let next = rule.next(onOrAfter: Date()) {
                Text("Next: \(next.formatted(.dateTime.weekday(.wide).month().day()))").font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: rule.kind) {
            if rule.kind == .everyNDays && rule.interval < 2 { rule.interval = 2 }
            if rule.kind == .weekly && rule.weekdays.isEmpty { rule.weekdays = [Calendar.current.component(.weekday, from: Date())] }
            if rule.kind == .monthlyNth && rule.ordinals.isEmpty { rule.ordinals = [1] }
            if rule.kind == .monthlyNth && rule.weekdays.isEmpty { rule.weekdays = [Calendar.current.component(.weekday, from: Date())] }
            if rule.kind == .monthlyDays && rule.monthDays.isEmpty { rule.monthDays = [Calendar.current.component(.day, from: Date())] }
            if rule.kind == .weekly || rule.kind == .daily { rule.interval = max(1, min(rule.interval, 8)) }
        }
    }

    private var weekdayButtons: some View {
        HStack {
            Text("Days")
            ForEach(weekdayOrder, id: \.self) { w in
                Toggle(short[w - 1], isOn: member(w, of: \.weekdays)).toggleStyle(.button)
            }
        }
    }

    private func member(_ n: Int, of path: WritableKeyPath<RepeatRule, Set<Int>>) -> Binding<Bool> {
        Binding(get: { rule[keyPath: path].contains(n) },
                set: { on in if on { rule[keyPath: path].insert(n) } else { rule[keyPath: path].remove(n) } })
    }
}

// MARK: - Today's routines (shown on Calendar, To-dos, menu bar, morning check-in)

struct TodayRoutinesStrip: View {
    @Environment(AppModel.self) private var model
    @State private var store = RoutineStore.shared
    var showManage = true
    @State private var editing: Routine?

    var body: some View {
        let today = store.occurrences(on: Date(), model: model)
        if !today.isEmpty || !store.lastAutoMoved.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !store.lastAutoMoved.isEmpty { AutoMovedBanner() }
                if !today.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        Label("Routines", systemImage: "repeat.circle.fill").font(.callout.bold()).foregroundStyle(.purple)
                            .padding(.top, 3)
                        WrapLayout(spacing: 6) {
                            ForEach(today) { o in RoutineChip(occurrence: o) { editing = o.routine } }
                        }
                        Spacer(minLength: 0)
                        if showManage {
                            Button("All routines") { store.showPage = true }.buttonStyle(.link).font(.caption).padding(.top, 4)
                        }
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color.purple.opacity(0.06))
            .sheet(item: $editing) { RoutineEditor(routine: $0) }
        }
    }
}

/// A habit you can tick, or a time block shown as a band.
struct RoutineChip: View {
    @Environment(AppModel.self) private var model
    let occurrence: RoutineOccurrence
    var onEdit: () -> Void = {}
    @State private var store = RoutineStore.shared

    var body: some View {
        let r = occurrence.routine
        let color = Color(hex: r.colorHex)
        let done = store.isDone(r, on: occurrence.day)
        let now = Date()
        let isNow = (occurrence.start ?? .distantFuture) <= now && (occurrence.end ?? .distantPast) > now
        let time = occurrence.start.map { s in
            r.kind == .block
                ? "\(s.formatted(date: .omitted, time: .shortened))–\((occurrence.end ?? s).formatted(date: .omitted, time: .shortened))"
                : s.formatted(date: .omitted, time: .shortened)
        }
        HStack(spacing: 5) {
            if r.kind == .habit {
                Button { store.toggleDone(r, on: occurrence.day) } label: {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle").foregroundStyle(done ? .green : color)
                }
                .buttonStyle(.plain)
                .help(done ? "Done. Click to undo." : "Click when it's done")
            } else {
                RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 4, height: 14)
            }
            Text(r.title).strikethrough(done).foregroundStyle(done ? .secondary : .primary)
            if let time { Text(time).foregroundStyle(.secondary).monospacedDigit() }
            if isNow { Text("now").font(.caption2.bold()).foregroundStyle(color) }
        }
        .font(.callout)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(color.opacity(isNow ? 0.22 : 0.10), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(isNow ? 0.7 : 0), lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture(count: 2, perform: onEdit)
        .contextMenu {
            if r.kind == .habit { Button(done ? "Not done" : "Done") { store.toggleDone(r, on: occurrence.day) } }
            Button("Edit routine…", action: onEdit)
            if r.fromCalendar { Button("Not a routine (back to the calendar)") { store.unroutine(r) } }
        }
        .help(r.kind == .habit ? "Double-click to edit" : "Time block · double-click to edit")
    }
}

/// "Moved 3 repeating events into Routines" with a way to check or undo.
struct AutoMovedBanner: View {
    @State private var store = RoutineStore.shared
    var body: some View {
        let moved = store.routines.filter { store.lastAutoMoved.contains($0.id) }
        HStack(spacing: 8) {
            Image(systemName: "sparkles").foregroundStyle(.purple)
            Text("Moved \(moved.count) repeating event\(moved.count == 1 ? "" : "s") into Routines: \(moved.map(\.title).prefix(4).joined(separator: ", "))\(moved.count > 4 ? "…" : "")")
                .lineLimit(2)
            Spacer()
            Button("Review") { store.showPage = true }
            Button("Undo all") { for r in moved { store.unroutine(r) }; store.lastAutoMoved = [] }
            Button { store.lastAutoMoved = [] } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).help("Looks right")
        }
        .font(.callout)
        .controlSize(.small)
    }
}

// MARK: - The Routines page

struct RoutinesView: View {
    @Environment(AppModel.self) private var model
    @State private var store = RoutineStore.shared
    @State private var editing: Routine?
    @State private var autoDetect = RoutineStore.shared.autoDetect

    var body: some View {
        let habits = store.routines.filter { $0.kind == .habit }
        let blocks = store.routines.filter { $0.kind == .block }
        let candidates = store.candidates(model: model)
        let todayHabits = store.occurrences(on: Date(), model: model).filter { $0.routine.kind == .habit }
        let doneToday = todayHabits.filter { store.isDone($0.routine, on: Date()) }.count
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("Routines").font(.title2.bold())
                if !todayHabits.isEmpty {
                    PilotPulsePill(
                        icon: doneToday == todayHabits.count ? "checkmark.circle.fill" : "repeat.circle",
                        text: "\(doneToday)/\(todayHabits.count) today",
                        tint: doneToday == todayHabits.count ? .green : .purple,
                        active: doneToday == todayHabits.count
                    )
                    .pilotRollingNumber(doneToday)
                }
                Spacer()
                Menu {
                    Toggle("Spot routines in my calendar automatically", isOn: $autoDetect)
                        .onChange(of: autoDetect) { store.autoDetect = autoDetect }
                    Divider()
                    Button("Check calendar now") { Task { await store.detect(model: model) } }
                        .disabled(store.detecting)
                } label: {
                    if store.detecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Calendar spotting", systemImage: "sparkle.magnifyingglass")
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Repeating events just for you (no other guests) that look like routines can move here automatically. Meetings never move.")
                Button { editing = Routine(title: "", rule: .daily) } label: { Label("New routine", systemImage: "plus") }
                    .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                    .controlSize(.small)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if !store.lastAutoMoved.isEmpty { AutoMovedBanner() }
                    WeekGlance()
                    if store.routines.isEmpty {
                        PilotEmpty(title: "No routines yet", symbol: "repeat.circle", message: "Routines are the things you do most days: a morning walk, a weekly review. Make one with New routine, or move repeating events from your calendar below.",
                                   tint: .teal, accent: "sparkles")
                            .frame(height: 320)
                    }
                    if !habits.isEmpty { section("To tick off", habits) }
                    if !blocks.isEmpty { section("Time blocks", blocks) }

                    if !candidates.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Repeating events in your calendar").font(.headline)
                            Text("Tick the ones that are routines. They'll move here and leave your calendar list. Meetings with other people stay put unless you move them yourself.")
                                .font(.caption).foregroundStyle(.secondary)
                            ForEach(candidates) { ev in CandidateRow(event: ev) }
                        }
                    }
                }
                .padding(16)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .themedBackground()
        }
        .sheet(item: $editing) { RoutineEditor(routine: $0) }
        .task { await store.loadAllRules(model: model) }
    }

    private func section(_ title: String, _ items: [Routine]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            ForEach(items) { r in RoutineRow(routine: r) { editing = r } }
        }
    }
}

private struct RoutineRow: View {
    @Environment(AppModel.self) private var model
    let routine: Routine
    let edit: () -> Void
    @State private var store = RoutineStore.shared

    var body: some View {
        let r = routine
        let todayOcc = store.occurrences(on: Date(), model: model).first { $0.routine.id == r.id }
        HStack(spacing: 10) {
            if r.kind == .habit, let o = todayOcc {
                let done = store.isDone(r, on: o.day)
                Button { store.toggleDone(r, on: o.day) } label: {
                    Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.title3).foregroundStyle(done ? .green : Color(hex: r.colorHex))
                }
                .buttonStyle(.plain)
            } else {
                Image(systemName: r.kind.icon).font(.title3).foregroundStyle(Color(hex: r.colorHex))
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(r.title).fontWeight(.semibold)
                    if r.paused { Text("paused").font(.caption2).padding(.horizontal, 5).background(.quaternary, in: Capsule()) }
                    if r.fromCalendar { Image(systemName: "calendar").font(.caption).foregroundStyle(.secondary).help("From your calendar") }
                }
                HStack(spacing: 6) {
                    Text(store.rule(for: r)?.summary ?? "Follows your calendar")
                    if let m = r.startMinutes {
                        Text("· \(Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date())!.formatted(date: .omitted, time: .shortened))")
                    }
                    if todayOcc != nil { Text("· today").foregroundStyle(.purple) }
                    else if let n = store.nextDay(r, model: model) { Text("· next \(n.formatted(.dateTime.weekday(.abbreviated).month().day()))") }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if r.kind == .habit {
                let s = store.streak(r, model: model)
                if s >= 2 {
                    Label("\(s) in a row", systemImage: "flame.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.orange.opacity(0.10), in: Capsule())
                }
            }
            Menu {
                Button("Edit…", action: edit)
                Button(r.paused ? "Resume" : "Pause") { var x = r; x.paused.toggle(); store.update(x) }
                Picker("Kind", selection: Binding(get: { r.kind }, set: { var x = r; x.kind = $0; store.update(x) })) {
                    ForEach(Routine.Kind.allCases) { Text($0.rawValue).tag($0) }
                }
                Divider()
                if r.fromCalendar {
                    Button("Not a routine (back to the calendar)") { store.unroutine(r) }
                } else {
                    Button("Delete routine", role: .destructive) { store.delete(r) }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
        }
        .padding(11)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.06)))
        .contentShape(Rectangle())
        .onTapGesture(count: 2, perform: edit)
    }
}

private struct CandidateRow: View {
    @Environment(AppModel.self) private var model
    let event: CalEvent
    @State private var store = RoutineStore.shared

    var body: some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(get: { false }, set: { if $0 { store.makeRoutine(from: event, model: model) } })) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(event.title)
                    Text("\(event.calendarName) · next \(event.start.formatted(.dateTime.weekday(.abbreviated).month().day().hour().minute()))\(event.attendeeCount > 0 ? " · with \(event.attendeeCount) other\(event.attendeeCount == 1 ? "" : "s")" : "")")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)
            Spacer()
            Button("Not a routine") { store.markNotRoutine(event) }.controlSize(.small)
                .help("Keep it in the calendar and stop suggesting it")
        }
    }
}

/// Seven days at a glance: which routines happen when.
private struct WeekGlance: View {
    @Environment(AppModel.self) private var model
    @State private var store = RoutineStore.shared

    var body: some View {
        let cal = Calendar.current
        let days = (0..<7).map { cal.date(byAdding: .day, value: $0, to: cal.startOfDay(for: Date()))! }
        if !store.routines.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("This week").font(.headline)
                HStack(alignment: .top, spacing: 6) {
                    ForEach(days, id: \.self) { day in
                        let isToday = cal.isDateInToday(day)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(isToday ? "Today" : day.formatted(.dateTime.weekday(.abbreviated)))
                                .font(.caption.bold())
                                .foregroundStyle(isToday ? .purple : .secondary)
                            ForEach(store.occurrences(on: day, model: model)) { o in
                                let done = store.isDone(o.routine, on: day)
                                HStack(spacing: 4) {
                                    Circle().fill(Color(hex: o.routine.colorHex)).frame(width: 6, height: 6)
                                    Text(o.routine.title).lineLimit(1).strikethrough(done)
                                }
                                .font(.caption2)
                                .foregroundStyle(done ? .secondary : .primary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .padding(8)
                        .background(isToday ? Color.purple.opacity(0.09) : Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(isToday ? Color.purple.opacity(0.22) : Color.clear))
                    }
                }
                .padding(8)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06)))
            }
        }
    }
}

// MARK: - Editing a routine

struct RoutineEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var routine: Routine
    @State private var store = RoutineStore.shared
    @State private var hasTime = false
    @State private var time = Date()

    init(routine: Routine) {
        _routine = State(initialValue: routine)
        _hasTime = State(initialValue: routine.startMinutes != nil)
        let m = routine.startMinutes ?? 9 * 60
        _time = State(initialValue: Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date())!)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(store.routines.contains { $0.id == routine.id } ? "Edit routine" : "New routine").font(.title3.bold())
            Form {
                TextField("Name", text: $routine.title, prompt: Text("e.g. Move the car for street sweeping"))
                Picker("Kind", selection: $routine.kind) {
                    ForEach(Routine.Kind.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                }
                if routine.fromCalendar {
                    LabeledContent("Repeats") {
                        Text(store.rule(for: routine)?.summary ?? "Follows your calendar")
                    }
                    Text("This one comes from your calendar, so the calendar decides when it happens. Change the times there, or use “Not a routine” to put it back.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    RepeatRuleEditor(rule: Binding(get: { routine.rule ?? .daily }, set: { routine.rule = $0 }))
                    Toggle("At a set time", isOn: $hasTime)
                    if hasTime {
                        DatePicker("Time", selection: $time, displayedComponents: .hourAndMinute)
                        Stepper("Lasts \(duration(Double(routine.durationMinutes * 60)))", value: $routine.durationMinutes, in: 5...720, step: routine.durationMinutes >= 60 ? 30 : 5)
                    }
                }
                if routine.kind == .habit {
                    Toggle("Notify me at the time", isOn: $routine.remind).disabled(!hasTime && !routine.fromCalendar)
                }
                LabeledContent("Color") { ColorMenu(hex: $routine.colorHex) }
                TextField("Notes", text: $routine.notes, axis: .vertical).lineLimit(1...4)
                Toggle("Paused (hidden until you resume it)", isOn: $routine.paused)
            }
            .formStyle(.grouped)
            HStack {
                if store.routines.contains(where: { $0.id == routine.id }) {
                    if routine.fromCalendar {
                        Button("Not a routine") { store.unroutine(routine); dismiss() }
                            .help("Put it back in the calendar list")
                    } else {
                        Button("Delete", role: .destructive) { store.delete(routine); dismiss() }
                    }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    if !routine.fromCalendar {
                        let c = Calendar.current.dateComponents([.hour, .minute], from: time)
                        routine.startMinutes = hasTime ? (c.hour ?? 9) * 60 + (c.minute ?? 0) : nil
                    }
                    routine.autoDetected = false
                    routine.title = routine.title.trimmingCharacters(in: .whitespaces)
                    store.update(routine)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(routine.title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 560, height: routine.fromCalendar ? 520 : 640)
    }
}

// MARK: - Repeating to-dos

extension TodoItem {
    var repeatRule: RepeatRule? {
        get {
            guard !repeatJSON.isEmpty, let d = repeatJSON.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(RepeatRule.self, from: d)
        }
        set {
            repeatJSON = newValue.flatMap { try? JSONEncoder().encode($0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        }
    }
}

extension AppModel {
    /// When a repeating to-do is ticked off, the next one appears with its new due date.
    func spawnNextRepeat(of t: TodoItem) {
        guard t.done, let rule = t.repeatRule else { return }
        if let id = t.nextRepeatID, let existing = todo(id: id), existing.isLive { return }   // already made
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: Date())
        let base = rule.fromLastDone ? Date() : max(cal.startOfDay(for: t.dueDate ?? Date()), todayStart)
        guard let nextDay = rule.next(after: base, lastDone: Date()) else { return }
        let time = t.dueDate.map { cal.dateComponents([.hour, .minute], from: $0) } ?? DateComponents(hour: 9, minute: 0)
        let due = cal.date(bySettingHour: time.hour ?? 9, minute: time.minute ?? 0, second: 0, of: nextDay)
        let nextRemind: Date?
        if let oldRemind = t.remindAt, let oldDue = t.dueDate, let due {
            let offset = oldRemind.timeIntervalSince(oldDue)
            nextRemind = due.addingTimeInterval(offset)
        } else {
            nextRemind = nil
        }
        let next = addTodo(title: t.title, notes: t.notes, priority: t.priority, due: due, remind: nextRemind, tagIDs: t.tagIDs, projectID: t.projectID)
        next.repeatRule = rule
        next.steps = t.steps.map { var s = $0; s.done = false; return s }
        t.nextRepeatID = next.id
        PilotMapBridge.shared.transferBackLinks(fromTodoID: t.id, toTodoID: next.id)
        save()
        scheduleTodo(next)
        PilotMapBridge.shared.notifyBridgeChanged()
    }
}

/// The Repeat control in a to-do.
struct TodoRepeatRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem
    @State private var custom = false
    @State private var draft = RepeatRule()

    var body: some View {
        TodoFieldRow {
            Label("Repeat", systemImage: "repeat")
        } controls: {
            Menu(todo.repeatRule?.summary ?? "Never") {
                Button("Never") { set(nil) }
                Divider()
                Button("Every day") { set(.everyNDays(1)) }
                Button("Every other day") { set(.everyNDays(2, fromLastDone: true)) }
                Button("Weekdays") { set(.weekly([2, 3, 4, 5, 6])) }
                Menu("Every week on…") {
                    ForEach([1, 2, 3, 4, 5, 6, 7], id: \.self) { wd in
                        Button("Every \(Calendar.current.weekdaySymbols[wd - 1])") {
                            set(.weekly([wd]))
                        }
                    }
                }
                Button("Every month on the \(RepeatRule.ordinal(dayOfMonth))") {
                    set(RepeatRule(kind: .monthlyDays, monthDays: [dayOfMonth]))
                }
                Divider()
                Button("Custom…") { draft = todo.repeatRule ?? .weekly([weekday]); custom = true }
            }
            .fixedSize()
            if todo.repeatRule != nil {
                Button("End") { set(nil) }
                    .controlSize(.small)
                    .buttonStyle(.bordered)
                    .help("Stop repeating this ongoing to-do")
            }
        }
        .sheet(isPresented: $custom) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Repeat “\(todo.title)”").font(.headline)
                Form { RepeatRuleEditor(rule: $draft) }.formStyle(.grouped)
                Text("When you tick it off, the next one appears with its new due date.").font(.caption).foregroundStyle(.secondary)
                HStack { Spacer(); Button("Cancel") { custom = false }; Button("Save") { set(draft); custom = false }.keyboardShortcut(.defaultAction) }
            }
            .padding(20).frame(width: 520, height: 480)
        }
    }

    private var base: Date { todo.dueDate ?? Date() }
    private var weekday: Int { Calendar.current.component(.weekday, from: base) }
    private var weekdayName: String { Calendar.current.weekdaySymbols[weekday - 1] }
    private var dayOfMonth: Int { Calendar.current.component(.day, from: base) }

    private func set(_ r: RepeatRule?) {
        var rule = r
        rule?.anchor = Calendar.current.startOfDay(for: base)
        todo.repeatRule = rule
        if rule != nil && todo.dueDate == nil {
            todo.dueDate = rule?.next(onOrAfter: Date()).flatMap { Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: $0) }
            model.scheduleTodo(todo)
        }
        model.save()
    }
}

/// Lays chips out left to right, wrapping onto new lines when the row is full (never squishing them).
struct WrapLayout: Layout {
    var spacing: CGFloat = 6

    /// Its natural size, but never wider than the row (long text wraps instead of being cut off).
    private func fit(_ s: LayoutSubview, _ width: CGFloat) -> CGSize {
        let natural = s.sizeThatFits(.unspecified)
        guard width.isFinite, natural.width > width else { return natural }
        return s.sizeThatFits(ProposedViewSize(width: width, height: nil))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxW = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, widest: CGFloat = 0
        for s in subviews {
            let size = fit(s, maxW)
            if x > 0 && x + size.width > maxW { y += rowH + spacing; x = 0; rowH = 0 }
            x += size.width + spacing
            rowH = max(rowH, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: min(widest, maxW), height: y + rowH)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let size = fit(s, bounds.width)
            if x > bounds.minX && x + size.width > bounds.maxX { y += rowH + spacing; x = bounds.minX; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowH = max(rowH, size.height)
        }
    }
}
