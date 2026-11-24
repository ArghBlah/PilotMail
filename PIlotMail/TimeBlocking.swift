import SwiftUI
import UniformTypeIdentifiers

// MARK: - Blocking time for a to-do on your calendar

extension AppModel {
    /// The first free stretch long enough for `minutes` that day (between 9:00, or now, and 9 PM),
    /// avoiding meetings and time you've already blocked for other to-dos.
    func freeSlot(on day: Date, minutes: Int) -> Date? {
        let cal = Calendar.current
        let need = Double(max(5, minutes) * 60)
        var start = cal.date(bySettingHour: 9, minute: 0, second: 0, of: day)!
        if cal.isDateInToday(day) {
            // From now, rounded up to the next quarter hour.
            let now = Date()
            let m = cal.component(.minute, from: now)
            let rounded = cal.date(bySettingHour: cal.component(.hour, from: now), minute: 0, second: 0, of: now)!
                .addingTimeInterval(Double(((m / 15) + 1) * 15 * 60))
            start = max(start, rounded)
        }
        let limit = cal.date(bySettingHour: 21, minute: 0, second: 0, of: day)!
        var busy = busyIntervals(on: day)
        for t in liveTodos where !t.done {
            if let s = t.blockStart, let e = t.blockEnd, cal.isDate(s, inSameDayAs: day) { busy.append(DateInterval(start: s, end: e)) }
        }
        busy.sort { $0.start < $1.start }
        var candidate = start
        for iv in busy where iv.end > candidate {
            if iv.start.timeIntervalSince(candidate) >= need { break }
            candidate = max(candidate, iv.end)
        }
        return candidate.addingTimeInterval(need) <= limit ? candidate : nil
    }

    /// Puts a real event on your calendar for the to-do, and remembers it on the to-do.
    func blockTime(for t: TodoItem, start: Date, minutes: Int, calendarKey: String) async {
        guard let cal = editableCalendars.first(where: { $0.id == calendarKey }) ?? editableCalendars.first else {
            errorMessage = "No calendar you can add events to. Check Settings → Calendars."
            return
        }
        let end = start.addingTimeInterval(Double(minutes * 60))
        var notes = "Time blocked in Pilot Mail for the to-do “\(t.title)”."
        if !t.conversationTitle.isEmpty { notes += "\nFrom the email: \(t.conversationTitle)" }
        if let s = t.nextStep { notes += "\nFirst step: \(s.text)" }
        await saveEvent(account: cal.account, calendarID: cal.cal.id, eventID: nil, title: t.title,
                        start: start, end: end, allDay: false, location: "", notes: notes)
        t.blockStart = start
        t.blockEnd = end
        save()
        UserDefaults.standard.set(cal.id, forKey: "blockCalendar")
    }

    /// Open to-dos that don't have upcoming time blocked yet, best first.
    var unblockedTodos: [TodoItem] {
        focusQueue().filter { ($0.blockEnd ?? .distantPast) < Date() }
    }
}

/// Which to-do is being scheduled, and on which day.
struct BlockRequest: Identifiable {
    let todo: TodoItem
    let day: Date
    var id: String { todo.id + "\(day.timeIntervalSince1970)" }
}

/// "Block time for this": picks the first free slot; you can change the time, length and calendar.
struct BlockTimeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let todo: TodoItem
    @State private var day: Date
    @State private var start = Date()
    @State private var minutes = 30
    @State private var calendarKey = UserDefaults.standard.string(forKey: "blockCalendar") ?? ""
    @State private var saving = false
    @State private var noRoom = false
    @State private var customLength = false
    private let lengths = [15, 20, 30, 45, 60, 90, 120, 180, 240]

    init(todo: TodoItem, day: Date) {
        self.todo = todo
        _day = State(initialValue: Calendar.current.startOfDay(for: day))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Block time on your calendar", systemImage: "calendar.badge.plus").font(.title3.bold())
            Text(todo.title).font(.headline)
            Form {
                DatePicker("Day", selection: $day, displayedComponents: .date)
                    .onChange(of: day) { suggest() }
                DatePicker("Starts", selection: $start, displayedComponents: .hourAndMinute)
                LabeledContent("Length") {
                    Menu(estimateText(minutes)) {
                        ForEach(lengths, id: \.self) { m in Button(estimateText(m)) { minutes = m; suggest() } }
                        Divider()
                        Button("Custom…") { customLength = true }
                    }
                    .fixedSize()
                    .popover(isPresented: $customLength, arrowEdge: .bottom) {
                        CustomDuration(minutes: minutes > 240 ? minutes : 300) { m in minutes = m; suggest() }
                    }
                }
                Picker("Calendar", selection: $calendarKey) {
                    ForEach(model.editableCalendars) { c in Text("\(c.cal.name) · \(c.accountLabel)").tag(c.id) }
                }
            }
            .formStyle(.grouped)
            .frame(height: 230)
            if noRoom {
                Label("That day looks full, so this starts at the time you pick and may overlap a meeting.", systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange)
            } else if let plan = model.plannedMinutes(todo), plan != todo.estimateMinutes {
                Text("Length is set from your estimate, adjusted for how long things usually take you.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    saving = true
                    Task {
                        let cal = Calendar.current
                        let t = cal.dateComponents([.hour, .minute], from: start)
                        let at = cal.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: day) ?? start
                        await model.blockTime(for: todo, start: at, minutes: minutes, calendarKey: calendarKey)
                        dismiss()
                    }
                } label: {
                    if saving { ProgressView().controlSize(.small) } else { Text("Block it") }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saving || model.editableCalendars.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 480)
        .onAppear {
            minutes = model.plannedMinutes(todo) ?? todo.estimateMinutes ?? 30
            if model.editableCalendars.first(where: { $0.id == calendarKey }) == nil {
                calendarKey = model.editableCalendars.first?.id ?? ""
            }
            suggest()
        }
    }

    private func suggest() {
        if let slot = model.freeSlot(on: day, minutes: minutes) {
            start = slot
            noRoom = false
        } else {
            start = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
            noRoom = true
        }
    }
}

/// The panel beside the Calendar: open to-dos you can drag onto a day.
struct PlanPanel: View {
    @Environment(AppModel.self) private var model
    @Binding var request: BlockRequest?

    var body: some View {
        let list = model.unblockedTodos
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text("To-dos").font(.headline)
                Text("Drag one onto a day to block time for it.").font(.caption).foregroundStyle(.secondary)
            }
            .padding(12)
            Divider()
            if list.isEmpty {
                ContentUnavailableView("Nothing to plan", systemImage: "checkmark.seal",
                                       description: Text("Every open to-do has time blocked, or there are none."))
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(list) { t in
                            PlanPanelRow(todo: t) { request = BlockRequest(todo: t, day: Date()) }
                        }
                    }
                    .padding(10)
                }
            }
        }
        .background(Color.secondary.opacity(0.04))
    }
}

private struct PlanPanelRow: View {
    @Environment(AppModel.self) private var model
    let todo: TodoItem
    let blockToday: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(todo.title).font(.callout).lineLimit(2)
                HStack(spacing: 6) {
                    if let p = model.plannedMinutes(todo) { Text("~\(estimateText(p))").foregroundStyle(.purple) }
                    if let d = todo.dueDate { Text(todo.needsNewDate ? "needs a date" : "due \(model.dayTitle(d))") }
                    if DayRhythm.shared.isPicked(todo.id) { Text("today's pick").foregroundStyle(.orange) }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(8)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .contentShape(Rectangle())
        .draggable(todo.id) {
            Label(todo.title, systemImage: "calendar.badge.plus")
                .padding(8).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        }
        .contextMenu { Button("Block Time Today…", action: blockToday) }
        .help("Drag onto a day in the calendar")
    }
}
