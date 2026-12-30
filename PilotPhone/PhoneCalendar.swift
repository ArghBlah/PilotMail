import SwiftUI

// MARK: - Calendar (iPhone 4.2)
//
// A month at a glance, with a dot under each day that has something on, and that day's events below.
// Tap a day to see it, tap an event to change it, + to add one. Uses your Google calendars (the ones ticked
// in Google Calendar), the same as the Today tab. iCloud accounts have no calendar here.

/// A calendar you can add events to, and the account it belongs to.
struct PhoneCalendarChoice: Hashable, Identifiable {
    let account: String
    let entry: CalListEntry
    var id: String { "\(account)|\(entry.id)" }
}

@MainActor
@Observable
final class PhoneCalendarStore {
    static let shared = PhoneCalendarStore()

    /// Events by month ("2026-11"), each covering the days the month grid shows (a few from either side).
    private(set) var months: [String: [CalEvent]] = [:]
    private(set) var calendars: [PhoneCalendarChoice] = []
    private(set) var loading = false
    var problem: String?

    static func monthKey(_ d: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month], from: d)
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    /// The first day the month grid shows, and the day after the last.
    static func gridRange(_ month: Date) -> (start: Date, end: Date) {
        let cal = Calendar.current
        let first = cal.date(from: cal.dateComponents([.year, .month], from: month)) ?? month
        let lead = (cal.component(.weekday, from: first) - cal.firstWeekday + 7) % 7
        let start = cal.date(byAdding: .day, value: -lead, to: first) ?? first
        let end = cal.date(byAdding: .day, value: 42, to: start) ?? start
        return (start, end)
    }

    func events(for month: Date) -> [CalEvent]? { months[Self.monthKey(month)] }

    /// What's on during one day (multi-day events show on every day they cover).
    func events(on day: Date, in month: Date) -> [CalEvent] {
        let cal = Calendar.current
        let start = cal.startOfDay(for: day)
        guard let end = cal.date(byAdding: .day, value: 1, to: start) else { return [] }
        return (months[Self.monthKey(month)] ?? []).filter { e in
            e.start < end && (e.end > start || e.start >= start)
        }
        .sorted { ($0.allDay ? 0 : 1, $0.start) < ($1.allDay ? 0 : 1, $1.start) }
    }

    /// Loads a month from Google, unless it's already here (`force` checks again).
    func load(_ month: Date, model: PhoneModel, force: Bool = false) async {
        let key = Self.monthKey(month)
        if !force, months[key] != nil { return }
        let range = Self.gridRange(month)
        loading = true
        defer { loading = false }
        var found: [CalEvent] = []
        var lists: [PhoneCalendarChoice] = []
        var failed: [String] = []
        for a in model.accounts where !a.isIMAP {
            guard let client = model.clients[a.email] else { continue }
            let api = CalendarAPI(client: client)
            do {
                for list in try await api.calendars() {
                    if list.canEdit { lists.append(PhoneCalendarChoice(account: a.email, entry: list)) }
                    guard list.selected ?? true else { continue }
                    found += (try? await api.events(in: list, from: range.start, to: range.end)) ?? []
                }
            } catch {
                failed.append(a.email)
            }
        }
        // Merge Apple Calendar (EventKit) events and editable calendars if enabled.
        let apple = PhoneAppleCalendar.shared
        if apple.enabled && apple.hasAccess {
            found += apple.events(from: range.start, to: range.end)
            lists += apple.editableChoices()
        }
        // The same meeting can be on two of your calendars: show it once.
        var seen: Set<String> = []
        months[key] = found.sorted { $0.start < $1.start }.filter { e in
            seen.insert("\(e.title.lowercased())|\(e.start.timeIntervalSince1970)|\(e.allDay)").inserted
        }
        if !lists.isEmpty { calendars = lists }
        problem = failed.isEmpty ? nil : "Couldn't check the calendar for \(failed.joined(separator: ", ")). Pull down to try again."
    }

    func canEdit(_ e: CalEvent) -> Bool {
        calendars.contains { $0.account == e.account && $0.entry.id == e.calendarID }
    }

    /// Adds, changes or deletes an event, then reloads the months it touches (and the Today tab).
    /// Returns a message if it didn't work.
    func save(_ body: EventBody, calendar: PhoneCalendarChoice?, existing: CalEvent?, model: PhoneModel) async -> String? {
        let account = existing?.account ?? calendar?.account ?? ""
        if account == PhoneAppleCalendar.accountKey {
            let calID = existing?.calendarID ?? calendar?.entry.id ?? ""
            let start = Self.eventDate(body.start) ?? Date()
            let end = Self.eventDate(body.end) ?? start.addingTimeInterval(3600)
            let allDay = body.start.date != nil
            let appleEnd = allDay ? (Calendar.current.date(byAdding: .day, value: -1, to: end) ?? end) : end
            do {
                try PhoneAppleCalendar.shared.save(
                    calendarID: calID,
                    eventID: existing?.eventID,
                    title: body.summary,
                    start: start,
                    end: max(start, appleEnd),
                    allDay: allDay,
                    location: body.location,
                    notes: body.description
                )
            } catch {
                return "Apple Calendar didn't save the event: \(error.localizedDescription)"
            }
            await reloadAfterChange(model)
            if let prev = existing {
                UndoHistory.shared.record("Edited “\(body.summary)”") { [weak self, weak model] in
                    guard let self, let model else { return false }
                    let oldBody = CalendarAPI.body(title: prev.title, start: prev.start, end: prev.end,
                                                   allDay: prev.allDay, location: prev.location, notes: prev.notes)
                    return await self.save(oldBody, calendar: nil, existing: prev, model: model) == nil
                }
            }
            return nil
        }
        guard let client = model.clients[account] else { return "That account needs to sign in again (Settings → Accounts)." }
        let api = CalendarAPI(client: client)
        do {
            if let e = existing {
                try await api.update(calendarID: e.calendarID, eventID: e.eventID, body)
            } else if let c = calendar {
                try await api.create(calendarID: c.entry.id, body)
            }
        } catch {
            return "Google didn't take the change: \(error.localizedDescription)"
        }
        await reloadAfterChange(model)
        if let prev = existing {
            UndoHistory.shared.record("Edited “\(body.summary)”") { [weak self, weak model] in
                guard let self, let model else { return false }
                let oldBody = CalendarAPI.body(title: prev.title, start: prev.start, end: prev.end,
                                               allDay: prev.allDay, location: prev.location, notes: prev.notes)
                return await self.save(oldBody, calendar: nil, existing: prev, model: model) == nil
            }
        }
        return nil
    }

    private static func eventDate(_ t: GTime) -> Date? {
        if let dt = t.dateTime {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let d = f.date(from: dt) { return d }
            f.formatOptions = [.withInternetDateTime]
            return f.date(from: dt)
        }
        if let ds = t.date {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd"
            return f.date(from: ds)
        }
        return nil
    }

    /// Adds a new Google Calendar event with guests (sends invitations via Google).
    func saveWithGuests(_ body: EventBody, guests: [String], calendar: PhoneCalendarChoice, model: PhoneModel) async -> String? {
        guard let client = model.clients[calendar.account] else {
            return "That account needs to sign in again (Settings → Accounts)."
        }
        let payload = GuestEventBody(
            summary: body.summary,
            description: body.description,
            location: body.location,
            start: body.start,
            end: body.end,
            recurrence: body.recurrence,
            attendees: guests.map { GoogleGuest(email: $0, responseStatus: "needsAction") }
        )
        let enc = calendar.entry.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "@#/"))) ?? calendar.entry.id
        do {
            _ = try await client.send("POST", "https://www.googleapis.com/calendar/v3/calendars/\(enc)/events?sendUpdates=all",
                                      body: payload, returning: GoogleInvite.self)
        } catch {
            return "Google didn't take the event: \(error.localizedDescription)"
        }
        await reloadAfterChange(model)
        return nil
    }

    func delete(_ e: CalEvent, model: PhoneModel) async -> String? {
        if e.account == PhoneAppleCalendar.accountKey {
            do {
                try PhoneAppleCalendar.shared.delete(eventID: e.eventID)
            } catch {
                return "Couldn't delete from Apple Calendar: \(error.localizedDescription)"
            }
            await reloadAfterChange(model)
            UndoHistory.shared.record("Deleted “\(e.title)”") { [weak self, weak model] in
                guard let self, let model else { return false }
                let body = CalendarAPI.body(title: e.title, start: e.start, end: e.end,
                                            allDay: e.allDay, location: e.location, notes: e.notes)
                let entry = CalListEntry(id: e.calendarID, summary: e.calendarName, summaryOverride: nil,
                                         backgroundColor: nil, accessRole: "owner", selected: true)
                return await self.save(body, calendar: PhoneCalendarChoice(account: e.account, entry: entry), existing: nil, model: model) == nil
            }
            return nil
        }
        guard let client = model.clients[e.account] else { return "That account needs to sign in again (Settings → Accounts)." }
        do {
            try await CalendarAPI(client: client).delete(calendarID: e.calendarID, eventID: e.eventID)
        } catch {
            return "Couldn't delete it: \(error.localizedDescription)"
        }
        await reloadAfterChange(model)
        UndoHistory.shared.record("Deleted “\(e.title)”") { [weak self, weak model] in
            guard let self, let model else { return false }
            let body = CalendarAPI.body(title: e.title, start: e.start, end: e.end,
                                        allDay: e.allDay, location: e.location, notes: e.notes)
            let entry = CalListEntry(id: e.calendarID, summary: e.calendarName, summaryOverride: nil,
                                     backgroundColor: nil, accessRole: "owner", selected: true)
            return await self.save(body, calendar: PhoneCalendarChoice(account: e.account, entry: entry), existing: nil, model: model) == nil
        }
        return nil
    }

    private func reloadAfterChange(_ model: PhoneModel) async {
        let loaded = Array(months.keys)
        months = [:]
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM"
        for k in loaded { if let d = f.date(from: k) { await load(d, model: model) } }
        await model.loadEvents()
    }
}

// MARK: - The Calendar tab

struct PhoneCalendarView: View {
    @Environment(PhoneModel.self) private var model
    @State private var store = PhoneCalendarStore.shared
    @State private var month = Date()
    @State private var selected = Calendar.current.startOfDay(for: Date())
    @State private var editing: PhoneEventEdit?
    @State private var showAvailability = false

    private var cal: Calendar { Calendar.current }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    PhoneMonthGrid(month: month, selected: $selected, store: store)
                        .listRowInsets(EdgeInsets(top: 4, leading: 8, bottom: 8, trailing: 8))
                        .simultaneousGesture(DragGesture(minimumDistance: 30).onEnded { g in
                            if g.translation.width < -40 { move(1) } else if g.translation.width > 40 { move(-1) }
                        })
                }

                Section {
                    let dayEvents = store.events(on: selected, in: month)
                    if store.events(for: month) == nil {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    } else if dayEvents.isEmpty {
                        Text("Nothing on. Tap + to add something.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(dayEvents) { e in
                        Button { editing = PhoneEventEdit(event: e, day: selected) } label: {
                            PhoneEventRow(event: e)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text(dayTitle)
                } footer: {
                    if let p = store.problem {
                        Text(p).foregroundStyle(.orange)
                    } else if model.accounts.allSatisfy(\.isIMAP) && !(PhoneAppleCalendar.shared.enabled && PhoneAppleCalendar.shared.hasAccess) {
                        Text("Add a Gmail account or turn on Apple Calendar in Settings → Calendars to see your events here.")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(month.formatted(.dateTime.month(.wide).year()))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { move(-1) } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("Previous month")
                    Button { move(1) } label: { Image(systemName: "chevron.right") }
                        .accessibilityLabel("Next month")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { showAvailability = true } label: { Image(systemName: "calendar.badge.clock") }
                        .accessibilityLabel("Share Availability")
                    Button("Today") {
                        month = Date()
                        selected = cal.startOfDay(for: Date())
                    }
                }
            }
            .contentMargins(.bottom, 80, for: .scrollContent)      // (4.6) room so the button never covers the last item
            .overlay(alignment: .bottomTrailing) {      // (4.6)
                let canAdd = !model.accounts.allSatisfy(\.isIMAP) || (PhoneAppleCalendar.shared.enabled && PhoneAppleCalendar.shared.hasAccess)
                PhoneNewButton(title: "New Event", disabled: !canAdd) {
                    editing = PhoneEventEdit(event: nil, day: selected)
                }
            }
            .refreshable { await store.load(month, model: model, force: true) }
            .task(id: PhoneCalendarStore.monthKey(month)) { await store.load(month, model: model) }
            .sheet(item: $editing) { e in PhoneEventEditor(edit: e) }
            .sheet(isPresented: $showAvailability) { PhoneAvailabilitySheet() }
        }
    }

    private var dayTitle: String {
        if cal.isDateInToday(selected) { return "Today" }
        if cal.isDateInTomorrow(selected) { return "Tomorrow" }
        return selected.formatted(.dateTime.weekday(.wide).day().month(.wide))
    }

    /// Next or previous month. The selected day moves to the 1st (or today, in this month).
    private func move(_ by: Int) {
        guard let m = cal.date(byAdding: .month, value: by, to: month) else { return }
        withAnimation(.snappy) {
            month = m
            if cal.isDate(m, equalTo: Date(), toGranularity: .month) {
                selected = cal.startOfDay(for: Date())
            } else {
                selected = cal.date(from: cal.dateComponents([.year, .month], from: m)) ?? m
            }
        }
    }
}

/// Six weeks of days, with up to three coloured dots for what's on.
struct PhoneMonthGrid: View {
    let month: Date
    @Binding var selected: Date
    let store: PhoneCalendarStore

    private var cal: Calendar { Calendar.current }

    var body: some View {
        let range = PhoneCalendarStore.gridRange(month)
        let days = (0..<42).compactMap { cal.date(byAdding: .day, value: $0, to: range.start) }
        let symbols = weekdaySymbols
        VStack(spacing: 4) {
            HStack(spacing: 0) {
                ForEach(Array(symbols.enumerated()), id: \.offset) { _, s in
                    Text(s).font(.caption2.weight(.semibold)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0), count: 7), spacing: 2) {
                ForEach(days, id: \.self) { d in
                    dayCell(d)
                }
            }
        }
    }

    private var weekdaySymbols: [String] {
        let s = cal.veryShortStandaloneWeekdaySymbols
        let i = cal.firstWeekday - 1
        return Array(s[i...] + s[..<i])
    }

    private func dayCell(_ d: Date) -> some View {
        let inMonth = cal.isDate(d, equalTo: month, toGranularity: .month)
        let isSelected = cal.isDate(d, inSameDayAs: selected)
        let isToday = cal.isDateInToday(d)
        let colors = Array(Set(store.events(on: d, in: month).map(\.calendarColor))).sorted().prefix(3)
        return Button {
            selected = cal.startOfDay(for: d)
        } label: {
            VStack(spacing: 3) {
                Text("\(cal.component(.day, from: d))")
                    .font(.callout.weight(isToday ? .bold : .regular))
                    .foregroundStyle(isSelected ? Color.white : isToday ? Color.accentColor : inMonth ? Color.primary : Color.secondary.opacity(0.6))
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(isSelected ? (isToday ? Color.accentColor : Color.primary.opacity(0.75)) : .clear))
                HStack(spacing: 2) {
                    ForEach(Array(colors), id: \.self) { c in
                        Circle().fill(Color(hex: c)).frame(width: 5, height: 5)
                    }
                }
                .frame(height: 5)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(d.formatted(date: .complete, time: .omitted) + (colors.isEmpty ? "" : ", has events"))
    }
}

// MARK: - Adding and changing an event

struct PhoneEventEdit: Identifiable {
    let id = UUID()
    let event: CalEvent?        // nil = new
    let day: Date
    var prefill: EventPrefill? = nil
}

struct PhoneEventEditor: View {
    let edit: PhoneEventEdit
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var store = PhoneCalendarStore.shared
    @State private var title = ""
    @State private var allDay = false
    @State private var start = Date()
    @State private var end = Date()
    @State private var location = ""
    @State private var notes = ""
    @State private var calendarID = ""
    @State private var inviteGuests = false
    @State private var working = false
    @State private var error: String?
    @State private var confirmDelete = false
    @AppStorage("phoneLastCalendar") private var lastCalendar = ""

    private var isNew: Bool { edit.event == nil }
    private var editable: Bool { edit.event.map { store.canEdit($0) } ?? true }

    var body: some View {
        let conferences = ConferenceDetector.detect(location: location, notes: notes)
        NavigationStack {
            Form {
                if !conferences.isEmpty {
                    Section("Meeting Link & Access") {
                        PhoneConferenceInfoCard(items: conferences)
                            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
                    }
                }
                Section {
                    TextField("Title", text: $title)
                    Toggle("All day", isOn: $allDay)
                    if allDay {
                        DatePicker("Starts", selection: startBinding, displayedComponents: .date)
                        DatePicker("Ends", selection: $end, in: start..., displayedComponents: .date)
                    } else {
                        DatePicker("Starts", selection: startBinding)
                        DatePicker("Ends", selection: $end, in: start...)
                    }
                }
                .disabled(!editable)

                Section {
                    TextField("Place or address", text: $location)
                    TextField("Notes", text: $notes, axis: .vertical).lineLimit(2...8)
                }
                .disabled(!editable)

                if isNew {
                    if let pre = edit.prefill, !pre.guests.isEmpty {
                        Section {
                            Toggle("Invite \(pre.guests.count == 1 ? pre.guestNames[0] : "\(pre.guests.count) people from this email")", isOn: $inviteGuests)
                        } footer: {
                            Text("Google Calendar sends invitations to: \(pre.guestNames.prefix(5).joined(separator: ", "))\(pre.guestNames.count > 5 ? "…" : "").")
                        }
                    }
                    Section("Calendar") {
                        if store.calendars.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView()
                                Text("Loading calendars…").font(.footnote).foregroundStyle(.secondary)
                            }
                        } else {
                            Picker("Add to", selection: $calendarID) {
                                ForEach(store.calendars) { c in
                                    Text(store.calendars.count > 1 && Set(store.calendars.map(\.account)).count > 1
                                         ? "\(c.entry.name) · \(c.account)" : c.entry.name)
                                        .tag(c.id)
                                }
                            }
                        }
                    }
                } else if let e = edit.event {
                    Section {
                        LabeledContent("Calendar", value: e.calendarName)
                        if !location.isEmpty,
                           let url = URL(string: "https://maps.apple.com/?q=\(location.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? "")") {
                            Link(destination: url) { Label("Directions in Maps", systemImage: "map") }
                        }
                        if let link = e.htmlLink, let url = URL(string: link) {
                            Link(destination: url) { Label("Open in Google Calendar", systemImage: "arrow.up.right.square") }
                        }
                        if editable {
                            Button("Delete Event", role: .destructive) { confirmDelete = true }
                        }
                    } footer: {
                        if !editable {
                            Text("This calendar is shared with you to look at, so it can't be changed here.")
                        } else if e.seriesID != nil {
                            Text("This one repeats. Changes here only affect this day's.")
                        }
                    }
                }

                if let error {
                    Section { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle(isNew ? "New Event" : (editable ? "Event" : edit.event?.title ?? "Event"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(editable ? "Cancel" : "Done") { dismiss() } }
                if editable {
                    ToolbarItem(placement: .confirmationAction) {
                        if working {
                            ProgressView()
                        } else {
                            Button(isNew ? "Add" : "Save") { Task { await save() } }
                                .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || (isNew && chosen == nil))
                        }
                    }
                }
            }
            .confirmationDialog("Delete \(edit.event?.title ?? "this event")?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { Task { await remove() } }
            } message: {
                Text((edit.event?.attendeeCount ?? 0) > 0 ? "Google may let the other people invited know." : "It's taken off your Google calendar.")
            }
            .onAppear(perform: fill)
            .task {
                if isNew && store.calendars.isEmpty {
                    await store.load(edit.day, model: model)
                    if calendarID.isEmpty {
                        calendarID = store.calendars.contains { $0.id == lastCalendar } ? lastCalendar : (store.calendars.first?.id ?? "")
                    }
                }
            }
        }
    }

    private var chosen: PhoneCalendarChoice? { store.calendars.first { $0.id == calendarID } }

    /// Moving the start moves the end too, so the event stays the same length.
    private var startBinding: Binding<Date> {
        Binding(get: { start }, set: { new in
            end = max(new, end.addingTimeInterval(new.timeIntervalSince(start)))
            start = new
        })
    }

    private func fill() {
        let cal = Calendar.current
        if let e = edit.event {
            title = e.title
            allDay = e.allDay
            start = e.start
            // Google's all-day end is the day after; the form shows the last day.
            end = e.allDay ? max(e.start, cal.date(byAdding: .day, value: -1, to: e.end) ?? e.end) : e.end
            location = e.location
            notes = e.notes
        } else if let pre = edit.prefill {
            title = pre.title
            allDay = pre.allDay
            start = pre.start
            end = max(pre.start, pre.end)
            location = pre.location
            notes = pre.notes
            calendarID = store.calendars.contains { $0.id == lastCalendar } ? lastCalendar : (store.calendars.first?.id ?? "")
        } else {
            // The next whole hour on the chosen day (or 9 a.m., for another day), for an hour.
            let base: Date
            if cal.isDateInToday(edit.day) {
                let next = cal.date(byAdding: .hour, value: 1, to: Date()) ?? Date()
                base = cal.date(bySetting: .minute, value: 0, of: next) ?? next
            } else {
                base = cal.date(bySettingHour: 9, minute: 0, second: 0, of: edit.day) ?? edit.day
            }
            start = base
            end = base.addingTimeInterval(3600)
            calendarID = store.calendars.contains { $0.id == lastCalendar } ? lastCalendar : (store.calendars.first?.id ?? "")
        }
    }

    private func save() async {
        working = true
        error = nil
        let body = CalendarAPI.body(title: title.trimmingCharacters(in: .whitespaces), start: start, end: max(start, end),
                                    allDay: allDay, location: location, notes: notes)
        if isNew { lastCalendar = calendarID }
        let err: String?
        if isNew, inviteGuests, let pre = edit.prefill, !pre.guests.isEmpty, let chosen, chosen.account != PhoneAppleCalendar.accountKey {
            err = await store.saveWithGuests(body, guests: pre.guests, calendar: chosen, model: model)
        } else {
            err = await store.save(body, calendar: chosen, existing: edit.event, model: model)
        }
        if let e = err {
            error = e
            working = false
        } else {
            dismiss()
        }
    }

    private func remove() async {
        guard let e = edit.event else { return }
        working = true
        if let msg = await store.delete(e, model: model) {
            error = msg
            working = false
        } else {
            dismiss()
        }
    }
}
