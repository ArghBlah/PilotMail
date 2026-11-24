import SwiftUI

/// Create or edit a Google Calendar event.
struct EventEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let event: CalEvent?

    @State private var title = ""
    @State private var start = Date()
    @State private var end = Date().addingTimeInterval(3600)
    @State private var allDay = false
    @State private var location = ""
    @State private var notes = ""
    @State private var calendarKey = ""   // "account|calendarID"
    @State private var saving = false

    var body: some View {
        Form {
            TextField("Title", text: $title)
            if event == nil {
                Picker("Calendar", selection: $calendarKey) {
                    ForEach(model.editableCalendars) { pair in
                        Text("\(pair.cal.name)  (\(pair.accountLabel))").tag("\(pair.account)|\(pair.cal.id)")
                    }
                }
            }
            Toggle("All day", isOn: $allDay)
            DatePicker("Starts", selection: $start, displayedComponents: allDay ? [.date] : [.date, .hourAndMinute])
            DatePicker("Ends", selection: $end, in: start..., displayedComponents: allDay ? [.date] : [.date, .hourAndMinute])
            TextField("Location", text: $location)
            TextField("Notes", text: $notes, axis: .vertical).lineLimit(3...8)
            if let ev = event, ev.seriesKey != nil {
                Toggle(isOn: Binding(
                    get: { RoutineStore.shared.isRoutine(ev) },
                    set: { on in
                        if on { RoutineStore.shared.makeRoutine(from: ev, model: model) }
                        else if let r = RoutineStore.shared.routine(for: ev) { RoutineStore.shared.unroutine(r) }
                    })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("This is a routine")
                        Text("Moves every repeat of it out of the calendar list and into Routines. Untick to put it back.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .onAppear(perform: load)
        .onChange(of: start) {
            if end < start { end = start.addingTimeInterval(allDay ? 0 : 3600) }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(event == nil ? "Create" : "Save") { Task { await save() } }
                    .disabled(title.isEmpty || calendarKey.isEmpty || saving)
            }
        }
    }

    private func load() {
        if let e = event {
            title = e.title; start = e.start; allDay = e.allDay
            // Google stores all-day end dates as the next day; show the real last day.
            end = e.allDay ? Calendar.current.date(byAdding: .day, value: -1, to: e.end) ?? e.end : e.end
            location = e.location; notes = e.notes
            calendarKey = "\(e.account)|\(e.calendarID)"
        } else {
            let cal = Calendar.current
            let nextHour = cal.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? Date()
            start = nextHour
            end = nextHour.addingTimeInterval(3600)
            if let first = model.editableCalendars.first(where: { $0.cal.id == $0.account }) ?? model.editableCalendars.first {
                calendarKey = "\(first.account)|\(first.cal.id)"
            }
        }
    }

    private func save() async {
        saving = true
        let parts = calendarKey.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        await model.saveEvent(account: parts[0], calendarID: parts[1], eventID: event?.eventID,
                              title: title, start: start, end: end, allDay: allDay,
                              location: location, notes: notes)
        dismiss()
    }
}

