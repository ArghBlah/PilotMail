import SwiftUI

/// Create or edit a calendar event (Google or Apple), including how it repeats.
struct EventEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let event: CalEvent?
    var startAt: Date? = nil          // new events: a day picked in the month view
    var prefill: EventPrefill? = nil  // (7.1) new events made from an email

    @State private var title = ""
    @State private var start = Date()
    @State private var end = Date().addingTimeInterval(3600)
    @State private var allDay = false
    @State private var location = ""
    @State private var notes = ""
    @State private var calendarKey = ""   // "account|calendarID"
    @State private var saving = false
    @State private var rule: EventRepeat?
    @State private var originalRule: EventRepeat?
    @State private var loadingRule = false
    @State private var askScope = false
    @State private var askDelete = false
    @State private var travel: TravelMode = .usual       // (6.2) how you'll get there
    @State private var inviteGuests = false              // (7.1) send the people on the email an invitation

    private var isSeries: Bool { event?.seriesID != nil }

    var body: some View {
        let conferences = ConferenceDetector.detect(location: location, notes: notes)
        Form {
            if !conferences.isEmpty {
                Section("Meeting Link & Access") {
                    ConferenceInfoCard(items: conferences)
                }
            }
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
            RepeatRow(rule: $rule, start: start, loading: loadingRule)
            // (7.1) Made from an email: invite the people on it (Google calendars send the invitations).
            if let p = prefill, !p.guests.isEmpty {
                if calendarKey.hasPrefix(AppleCalendar.accountKey + "|") {
                    Text("To invite \(p.guestNames.joined(separator: ", ")), choose a Google calendar. Apple Calendar can't send invitations from here.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Toggle(isOn: $inviteGuests) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Invite the people on the email")
                            Text(p.guestNames.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
            if isSeries {
                Text("This is a repeating event. When you save, you can change just this one or all of them.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            TextField("Location", text: $location)
            // (6.2) When to leave: only for events somewhere you go to.
            if !location.trimmingCharacters(in: .whitespaces).isEmpty && !TripMaths.isVirtual(location) && !allDay {
                LabeledContent("Getting there") { TravelChoice(mode: $travel) }
                if let ev = event, let p = TravelPlanner.shared.plan(for: ev) {
                    LeaveLabel(plan: p).font(.caption)
                    if let tip = p.weatherTip { Label(tip, systemImage: "cloud.sun").font(.caption).foregroundStyle(.secondary) }
                } else if let ev = event, let why = TravelPlanner.shared.problem(for: ev) {
                    Text(why).font(.caption).foregroundStyle(.secondary)
                }
            }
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
        .frame(width: 500)
        .onAppear(perform: load)
        .task {
            guard let ev = event, ev.seriesID != nil else { return }
            loadingRule = true
            let r = await model.repeatRule(for: ev)
            rule = r
            originalRule = r
            loadingRule = false
        }
        .onChange(of: start) {
            if end < start { end = start.addingTimeInterval(allDay ? 0 : 3600) }
        }
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            if event != nil {
                ToolbarItem(placement: .destructiveAction) {
                    Button("Delete", role: .destructive) {
                        if isSeries { askDelete = true } else { Task { if let e = event { await model.deleteEvent(e) }; dismiss() } }
                    }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(event == nil ? "Create" : "Save") {
                    // Changing how a series repeats only makes sense for the whole series.
                    if isSeries && rule == originalRule { askScope = true }
                    else { Task { await save(isSeries ? .series : .single) } }
                }
                .disabled(title.isEmpty || calendarKey.isEmpty || saving || loadingRule)
            }
        }
        .confirmationDialog("Change a repeating event", isPresented: $askScope) {
            Button("Only This Event") { Task { await save(.single) } }
            Button("All Events in the Series") { Task { await save(.series) } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("“All events” keeps each one on its own day and moves them by the same amount you moved this one.")
        }
        .confirmationDialog("Delete a repeating event", isPresented: $askDelete) {
            Button("Delete Only This Event", role: .destructive) {
                Task { if let e = event { await model.deleteEvent(e) }; dismiss() }
            }
            Button("Delete All Events in the Series", role: .destructive) {
                Task { if let e = event { await model.deleteSeries(e) }; dismiss() }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func load() {
        if let e = event {
            title = e.title; start = e.start; allDay = e.allDay
            // Google stores all-day end dates as the next day; show the real last day.
            end = e.allDay ? Calendar.current.date(byAdding: .day, value: -1, to: e.end) ?? e.end : e.end
            location = e.location; notes = e.notes
            travel = TravelPlanner.shared.mode(for: e)
            calendarKey = "\(e.account)|\(e.calendarID)"
        } else {
            let cal = Calendar.current
            if let day = startAt, !cal.isDateInToday(day) {
                start = cal.date(bySettingHour: 9, minute: 0, second: 0, of: day) ?? day
            } else {
                start = cal.nextDate(after: Date(), matching: DateComponents(minute: 0), matchingPolicy: .nextTime) ?? Date()
            }
            end = start.addingTimeInterval(3600)
            if let p = prefill {                 // (7.1) from an email
                title = p.title; start = p.start; end = p.end; allDay = p.allDay
                location = p.location; notes = p.notes
            }
            if let first = model.editableCalendars.first(where: { $0.cal.id == $0.account }) ?? model.editableCalendars.first {
                calendarKey = "\(first.account)|\(first.cal.id)"
            }
        }
    }

    private func save(_ scope: EventScope) async {
        saving = true
        let parts = calendarKey.split(separator: "|", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return }
        TravelPlanner.shared.setMode(travel, event: event, title: title, start: start)     // (6.2)
        if event == nil, inviteGuests, let p = prefill, !p.guests.isEmpty, parts[0] != AppleCalendar.accountKey {
            await model.createEventWithGuests(account: parts[0], calendarID: parts[1], title: title, start: start, end: end,
                                              allDay: allDay, location: location, notes: notes, guests: p.guests, rule: rule)
        } else {
            await model.saveEvent(account: parts[0], calendarID: parts[1], event: event,
                                  title: title, start: start, end: end, allDay: allDay,
                                  location: location, notes: notes, rule: rule, scope: scope)
        }
        Task { await TravelPlanner.shared.update(model) }
        dismiss()
    }
}
