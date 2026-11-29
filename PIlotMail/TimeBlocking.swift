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
    /// (8.6) Only remembered if the calendar accepted it; otherwise says so and returns false.
    @discardableResult
    func blockTime(for t: TodoItem, start: Date, minutes: Int, calendarKey: String) async -> Bool {
        guard let cal = editableCalendars.first(where: { $0.id == calendarKey }) ?? editableCalendars.first else {
            errorMessage = "No calendar you can add events to. Check Settings → Calendars."
            return false
        }
        let end = start.addingTimeInterval(Double(minutes * 60))
        var notes = "Time blocked in Pilot Mail for the to-do “\(t.title)”."
        if !t.conversationTitle.isEmpty { notes += "\nFrom the email: \(t.conversationTitle)" }
        if let s = t.nextStep { notes += "\nFirst step: \(s.text)" }
        let saved = await saveEvent(account: cal.account, calendarID: cal.cal.id, eventID: nil, title: t.title,
                                    start: start, end: end, allDay: false, location: "", notes: notes)
        guard saved else { return false }
        t.blockStart = start
        t.blockEnd = end
        save()
        UserDefaults.standard.set(cal.id, forKey: "blockCalendar")
        return true
    }

    /// Open to-dos that don't have upcoming time blocked yet, best first.
    var unblockedTodos: [TodoItem] {
        focusQueue().filter { ($0.blockEnd ?? .distantPast) < Date() }
    }

    /// Opens "Block time on your calendar" for a to-do (4.8.1). The window is shown by the main window,
    /// not by the to-do's row, and a moment after the click: opening it from inside the list, in the same
    /// moment the click changed the list, froze the app.
    func askToBlock(_ t: TodoItem) {
        let day = t.dueDate.map { max($0, Date()) } ?? Date()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.blockRequest = BlockRequest(todo: t, day: day)
        }
    }
}

/// Which to-do is being scheduled, and on which day.
struct BlockRequest: Identifiable {
    let todo: TodoItem
    let day: Date
    var id: String { todo.id + "\(day.timeIntervalSince1970)" }
}

/// "Block time for this": picks the first free slot; you can change the time, length and calendar.
/// (4.8.2) Rebuilt with plain rows: no grouped Form at a fixed height, no Menu with fixedSize and a popover,
/// and the starting values worked out before it appears instead of being changed as it opens.
/// Together those made SwiftUI's layout go round in circles and freeze the app.
struct BlockTimeSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let todo: TodoItem
    @State private var day: Date
    @State private var start: Date
    @State private var minutes: Int
    @State private var calendarKey: String
    @State private var noRoom: Bool
    @State private var saving = false
    @State private var failed = false
    private let lengths = [15, 20, 30, 45, 60, 90, 120, 180, 240, 300, 360, 480]
    private let calendars: [AppModel.EditableCalendar]
    private let adjusted: Bool

    @MainActor init(todo: TodoItem, day: Date, model: AppModel) {
        self.todo = todo
        let d = Calendar.current.startOfDay(for: day)
        let planned = model.plannedMinutes(todo)
        let m = planned ?? todo.estimateMinutes ?? 30
        let cals = model.editableCalendars
        let saved = UserDefaults.standard.string(forKey: "blockCalendar") ?? ""
        let slot = model.freeSlot(on: d, minutes: m)
        calendars = cals
        adjusted = planned != nil && planned != todo.estimateMinutes
        _day = State(initialValue: d)
        _minutes = State(initialValue: m)
        _calendarKey = State(initialValue: cals.contains { $0.id == saved } ? saved : (cals.first?.id ?? ""))
        _start = State(initialValue: slot ?? Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: d) ?? d)
        _noRoom = State(initialValue: slot == nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Block time on your calendar", systemImage: "calendar.badge.plus").font(.title3.bold())
            Text(todo.title).font(.headline).lineLimit(2)

            row("Day") {
                DatePicker("", selection: $day, displayedComponents: .date)
                    .labelsHidden()
                    .datePickerStyle(.field)
            }
            row("Starts") {
                DatePicker("", selection: $start, displayedComponents: .hourAndMinute)
                    .labelsHidden()
                    .datePickerStyle(.field)
            }
            row("Length") {
                Picker("", selection: $minutes) {
                    ForEach(lengthChoices, id: \.self) { m in Text(estimateText(m)).tag(m) }
                }
                .labelsHidden()
                .frame(width: 140)
            }
            row("Calendar") {
                if calendars.isEmpty {
                    Text("No calendar you can add to. Check Settings → Calendars.").foregroundStyle(.secondary)
                } else {
                    Picker("", selection: $calendarKey) {
                        ForEach(calendars) { c in Text("\(c.cal.name) · \(c.accountLabel)").tag(c.id) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 300)
                }
            }

            if noRoom {
                Label("That day looks full, so this starts at the time you pick and may overlap a meeting.", systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange)
            } else if adjusted {
                Text("Length is set from your estimate, adjusted for how long things usually take you.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if failed {
                Label("Your calendar didn't accept it, so nothing was blocked. Check you're online and try again.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    saving = true
                    failed = false
                    Task {
                        let cal = Calendar.current
                        let t = cal.dateComponents([.hour, .minute], from: start)
                        let at = cal.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: day) ?? start
                        // (8.6) Stays open if it didn't work, so you can try again.
                        if await model.blockTime(for: todo, start: at, minutes: minutes, calendarKey: calendarKey) {
                            dismiss()
                        } else {
                            saving = false
                            failed = true
                        }
                    }
                } label: {
                    if saving { ProgressView().controlSize(.small) } else { Text("Block it") }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saving || calendars.isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(width: 460, alignment: .leading)
        // Changing the day or length picks a new free time (after the change, never during drawing).
        .onChange(of: day) { suggest() }
        .onChange(of: minutes) { suggest() }
    }

    /// The usual lengths, plus your estimate if it's an unusual one (say 35 min).
    private var lengthChoices: [Int] {
        lengths.contains(minutes) ? lengths : (lengths + [minutes]).sorted()
    }

    private func row<C: View>(_ label: String, @ViewBuilder _ content: () -> C) -> some View {
        HStack(spacing: 10) {
            Text(label).frame(width: 70, alignment: .trailing).foregroundStyle(.secondary)
            content()
            Spacer(minLength: 0)
        }
    }

    private func suggest() {
        if let slot = model.freeSlot(on: day, minutes: minutes) {
            if start != slot { start = slot }
            if noRoom { noRoom = false }
        } else {
            let nine = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
            if start != nine { start = nine }
            if !noRoom { noRoom = true }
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
                PilotEmpty(title: "Nothing to plan", symbol: "calendar.badge.checkmark", message: "Every open to-do has time blocked, or there are none.", tint: .green)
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
