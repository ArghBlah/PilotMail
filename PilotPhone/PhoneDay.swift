import SwiftUI

// MARK: - Your day and your to-dos (iPhone 3.0)
//
// Today: what needs a new date (calmly, not "overdue"), your calendar, and what's due today, crossing off as you go.
// To-dos: everything else, in Today / Upcoming / Anytime, and a project filter. Tap one to change it.
// Swipe right to tick off, left for Tomorrow or Delete.

// MARK: Today

struct PhoneTodayView: View {
    @Environment(PhoneModel.self) private var model
    @State private var todos = PhoneTodos.shared
    @State private var sync = PhoneSync.shared
    @State private var editing: TodoEdit?

    var body: some View {
        NavigationStack {
            List {
                if PhoneExpiryBannerState.shared.shouldShow { Section { PhoneRenewBanner() } }
                if let p = sync.problem { Section { PhoneSyncProblem(text: p) } }

                // Compact Today pulse strip matching macOS's TodayPulseRail.
                if !todayEvents.isEmpty || !dueToday.isEmpty || !todos.needsNewDate.isEmpty {
                    Section {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                if !todayEvents.isEmpty {
                                    Label("\(todayEvents.count) event\(todayEvents.count == 1 ? "" : "s")", systemImage: "calendar")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10).padding(.vertical, 6)
                                        .background(Color.blue.opacity(0.12), in: Capsule())
                                        .foregroundStyle(.blue)
                                }
                                if !dueToday.isEmpty {
                                    let doneCount = dueToday.filter(\.done).count
                                    Label("\(doneCount)/\(dueToday.count) done", systemImage: doneCount == dueToday.count ? "checkmark.circle.fill" : "checklist")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10).padding(.vertical, 6)
                                        .background((doneCount == dueToday.count ? Color.green : Color.accentColor).opacity(0.12), in: Capsule())
                                        .foregroundStyle(doneCount == dueToday.count ? .green : Color.accentColor)
                                }
                                if !todos.needsNewDate.isEmpty {
                                    Label("\(todos.needsNewDate.count) need date", systemImage: "calendar.badge.exclamationmark")
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10).padding(.vertical, 6)
                                        .background(Color.orange.opacity(0.12), in: Capsule())
                                        .foregroundStyle(.orange)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .listRowBackground(Color.clear)
                    }
                }

                if !todos.needsNewDate.isEmpty {
                    Section {
                        ForEach(todos.needsNewDate) { t in
                            PhoneTodoRow(todo: t) { editing = .edit(t) }
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button("Today") { withAnimation { todos.move(t, toDaysFromNow: 0) } }.tint(.blue)
                                    Button("Tomorrow") { withAnimation { todos.move(t, toDaysFromNow: 1) } }.tint(.indigo)
                                }
                                .modifier(DoneSwipe(todo: t))
                        }
                    } header: {
                        Text("Needs a new date")
                    } footer: {
                        Text("Swipe left to move one to today or tomorrow, or tap it to pick a day.")
                    }
                }

                Section {
                    if todayEvents.isEmpty {
                        let hasCalendars = model.accounts.contains { !$0.isIMAP } || (PhoneAppleCalendar.shared.enabled && PhoneAppleCalendar.shared.hasAccess)
                        Text(hasCalendars ? "Nothing on your calendar today." : "Add a Gmail account or enable Apple Calendar in Settings to see your events here.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(todayEvents) { e in PhoneEventRow(event: e) }
                } header: {
                    Text("Calendar")
                } footer: {
                    if let p = model.calendarProblem { Text(p) }
                }

                Section("Due today") {
                    if dueToday.isEmpty {
                        Text("Nothing due today.").foregroundStyle(.secondary)
                    }
                    ForEach(dueToday) { t in
                        PhoneTodoRow(todo: t) { editing = .edit(t) }
                            .modifier(DoneSwipe(todo: t))
                            .modifier(LaterSwipe(todo: t))
                    }
                }

                if !tomorrowEvents.isEmpty {
                    Section("Tomorrow's calendar") {
                        ForEach(tomorrowEvents) { e in PhoneEventRow(event: e) }
                    }
                }
            }
            .navigationTitle(Date().formatted(.dateTime.weekday(.wide).day().month(.wide)))
            .navigationBarTitleDisplayMode(.large)
            .refreshable { await refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if sync.busy { ProgressView() }
                }
            }
            .contentMargins(.bottom, 80, for: .scrollContent)      // (4.6) room so the button never covers the last item
            .overlay(alignment: .bottomTrailing) {      // (4.6)
                PhoneNewButton(title: "New To-do for Today") { editing = .new(Self.newForToday()) }
            }
            .sheet(item: $editing) { PhoneTodoEditor(edit: $0) }
            .task {
                if (model.eventsLoaded ?? .distantPast) < Date().addingTimeInterval(-300) { await model.loadEvents() }
            }
        }
    }

    private func refresh() async {
        await sync.syncNow()
        await model.loadEvents()
    }

    /// Due today, plus anything you ticked off today.
    private var dueToday: [TodoItem] {
        var list = todos.today
        for t in todos.doneToday where !list.contains(where: { $0.id == t.id }) { list.append(t) }
        return list
    }

    private var todayEvents: [CalEvent] {
        let cal = Calendar.current
        let end = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        return model.events.filter { $0.start < end && $0.end > cal.startOfDay(for: Date()) }
            .sorted { a, b in a.allDay != b.allDay ? a.allDay : a.start < b.start }
    }

    private var tomorrowEvents: [CalEvent] {
        let cal = Calendar.current
        let start = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: Date()))!
        return model.events.filter { $0.start >= start }
            .sorted { a, b in a.allDay != b.allDay ? a.allDay : a.start < b.start }
    }

    /// A new to-do for today, at 5 pm (or in an hour, if it's later than that).
    static func newForToday() -> TodoForm {
        var f = TodoForm()
        f.hasDue = true
        let five = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: Date()) ?? Date()
        f.due = five > Date() ? five : Date().addingTimeInterval(3600)
        return f
    }
}

/// One calendar event: its time, title and where.
struct PhoneEventRow: View {
    let event: CalEvent

    var body: some View {
        let now = Date()
        let happening = !event.allDay && event.start <= now && event.end > now
        let finished = !event.allDay && event.end < now
        HStack(alignment: .center, spacing: 10) {
            Capsule()
                .fill(Color(hex: event.calendarColor))
                .frame(width: 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(event.title).font(.body.weight(happening ? .semibold : .regular)).lineLimit(2)
                Text(time + (happening ? " · now" : "")).font(.caption).foregroundStyle(happening ? Color.accentColor : Color.secondary)
                if !event.location.isEmpty {
                    Text(event.location).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            if !finished, let conf = ConferenceDetector.detect(event: event).first {
                Link(destination: conf.joinURL) {
                    Label("Join", systemImage: "video.fill")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(happening ? Color.accentColor : Color.accentColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(happening ? Color.white : Color.accentColor)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Join \(conf.platform.rawValue)")
            } else if let link = event.htmlLink, let url = URL(string: link) {
                Link(destination: url) { Image(systemName: "arrow.up.right.square") }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Open in Google Calendar")
            }
        }
        .opacity(finished ? 0.5 : 1)
        .accessibilityElement(children: .combine)
    }

    private var time: String {
        if event.allDay { return "All day" }
        return "\(event.start.formatted(date: .omitted, time: .shortened)) – \(event.end.formatted(date: .omitted, time: .shortened))"
    }
}

// MARK: To-dos

struct PhoneTodoListView: View {
    @State private var todos = PhoneTodos.shared
    @State private var sync = PhoneSync.shared
    @State private var editing: TodoEdit?
    @State private var projectFilter: String?           // nil = everything
    @State private var showCompleted = false
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            List {
                if let p = sync.problem { Section { PhoneSyncProblem(text: p) } }
                if sync.service == .off && todos.live.isEmpty {
                    Section {
                        Text("Your Mac's to-dos can show up here. Turn on sync and choose the same Google Drive or Dropbox as your Mac.")
                            .font(.footnote).foregroundStyle(.secondary)
                        NavigationLink("Set Up Sync") { PhoneSyncSettings() }
                    }
                }
                section("Needs a new date", filtered(todos.needsNewDate))
                section("Today", filtered(todos.today.filter { !$0.done }))
                section("Upcoming", filtered(todos.upcoming))
                section("Anytime", filtered(todos.anytime))
                let done = filtered(todos.completed)
                if !done.isEmpty {
                    Section {
                        if showCompleted {
                            ForEach(done) { t in
                                PhoneTodoRow(todo: t) { editing = .edit(t) }.modifier(DoneSwipe(todo: t))
                            }
                            Button("Clear Completed") { confirmClear = true }
                        }
                    } header: {
                        Button { withAnimation { showCompleted.toggle() } } label: {
                            HStack {
                                Text("Done (\(done.count))")
                                Image(systemName: showCompleted ? "chevron.down" : "chevron.right").font(.caption2)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .overlay {
                if filtered(todos.live.filter { !$0.done }).isEmpty && sync.service != .off {
                    ContentUnavailableView("Nothing to do", systemImage: "checkmark.circle",
                                           description: Text(projectFilter == nil ? "Tap + to add a to-do." : "Nothing open in this project."))
                }
            }
            .navigationTitle(todos.project(projectFilter)?.name ?? "To-dos")
            .refreshable { await sync.syncNow() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        Button { projectFilter = nil } label: {
                            if projectFilter == nil { Label("Everything", systemImage: "checkmark") } else { Text("Everything") }
                        }
                        if !todos.openProjects.isEmpty { Divider() }
                        ForEach(todos.openProjects) { p in
                            Button { projectFilter = p.id } label: {
                                if projectFilter == p.id { Label(p.name, systemImage: "checkmark") } else { Text(p.name) }
                            }
                        }
                    } label: {
                        Image(systemName: projectFilter == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                    }
                    .accessibilityLabel("Choose a Project")
                }
            }
            .contentMargins(.bottom, 80, for: .scrollContent)      // (4.6) room so the button never covers the last item
            .overlay(alignment: .bottomTrailing) {      // (4.6)
                PhoneNewButton(title: "New To-do") {
                    var f = TodoForm()
                    f.projectID = projectFilter
                    editing = .new(f)
                }
            }
            .sheet(item: $editing) { PhoneTodoEditor(edit: $0) }
            .confirmationDialog("Clear the done to-dos?", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("Clear Completed") { withAnimation { todos.clearCompleted() } }
            } message: {
                Text("They move to the Completed list on your Mac.")
            }
        }
    }

    private func filtered(_ list: [TodoItem]) -> [TodoItem] {
        guard let p = projectFilter else { return list }
        return list.filter { $0.projectID == p }
    }

    @ViewBuilder
    private func section(_ title: String, _ list: [TodoItem]) -> some View {
        if !list.isEmpty {
            Section(title) {
                ForEach(list) { t in
                    PhoneTodoRow(todo: t) { editing = .edit(t) }
                        .modifier(DoneSwipe(todo: t))
                        .modifier(LaterSwipe(todo: t))
                }
            }
        }
    }
}

/// Swipe right to tick off (or un-tick).
struct DoneSwipe: ViewModifier {
    let todo: TodoItem
    func body(content: Content) -> some View {
        content.swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button { withAnimation { PhoneTodos.shared.toggleDone(todo) } } label: {
                Label(todo.done ? "Not Done" : "Done", systemImage: todo.done ? "arrow.uturn.backward" : "checkmark")
            }
            .tint(.green)
        }
    }
}

/// Swipe left: Tomorrow, or Delete.
struct LaterSwipe: ViewModifier {
    let todo: TodoItem
    func body(content: Content) -> some View {
        content.swipeActions(edge: .trailing) {
            Button(role: .destructive) { withAnimation { PhoneTodos.shared.delete(todo) } } label: { Label("Delete", systemImage: "trash") }
            if !todo.done {
                Button { withAnimation { PhoneTodos.shared.move(todo, toDaysFromNow: 1) } } label: { Label("Tomorrow", systemImage: "arrow.right") }
                    .tint(.indigo)
            }
        }
    }
}

/// One to-do: a circle to tick it off, then what it is, when, and where it belongs.
struct PhoneTodoRow: View {
    let todo: TodoItem
    let open: () -> Void

    var body: some View {
        let store = PhoneTodos.shared
        HStack(alignment: .top, spacing: 10) {
            Button { withAnimation { store.toggleDone(todo) } } label: {
                Image(systemName: todo.done ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(todo.done ? Color.green : (todo.priority == .high ? Color.orange : Color.secondary))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(todo.done ? "Mark not done" : "Mark done")

            Button(action: open) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(todo.title)
                        .strikethrough(todo.done)
                        .foregroundStyle(todo.done ? Color.secondary : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    let details = detailLine(store)
                    if !details.isEmpty {
                        Text(details).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let next = todo.phoneSteps.first(where: { !$0.done }), !todo.done {
                        Text("Next: \(next.text)").font(.caption).foregroundStyle(Color.accentColor).lineLimit(1)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .accessibilityElement(children: .combine)
    }

    private func detailLine(_ store: PhoneTodos) -> String {
        var parts: [String] = []
        if let d = todo.dueDate { parts.append(Self.when(d)) }
        if todo.phoneRepeatRule != nil { parts.append("Repeats") }
        if let p = store.project(todo.projectID) { parts.append(p.name) }
        let steps = todo.phoneSteps
        if !steps.isEmpty { parts.append("\(steps.filter(\.done).count) of \(steps.count) steps") }
        if todo.conversationKey != nil { parts.append("From an email") }
        return parts.joined(separator: " · ")
    }

    /// "Today 5:00 PM", "Tomorrow", "Fri 28 Nov".
    static func when(_ d: Date) -> String {
        let cal = Calendar.current
        let time = d.formatted(date: .omitted, time: .shortened)
        if cal.isDateInToday(d) { return "Today \(time)" }
        if cal.isDateInTomorrow(d) { return "Tomorrow \(time)" }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        return d.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
    }
}

/// A sync problem, with the way to fix it.
struct PhoneSyncProblem: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "arrow.triangle.2.circlepath.circle")
            .font(.footnote)
            .foregroundStyle(.orange)
    }
}

// MARK: - Changing a to-do

enum TodoEdit: Identifiable {
    case new(TodoForm)
    case edit(TodoItem)
    var id: String {
        switch self {
        case .new: return "new"
        case .edit(let t): return t.id
        }
    }
}

struct PhoneTodoEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PhoneModel.self) private var model
    let edit: TodoEdit
    @State private var form = TodoForm()
    @State private var loaded = false
    @State private var newStep = ""
    @State private var confirmDelete = false
    @State private var store = PhoneTodos.shared
    @FocusState private var titleFocused: Bool

    private var existing: TodoItem? {
        if case .edit(let t) = edit { return t }
        return nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("What needs doing?", text: $form.title, axis: .vertical)
                        .focused($titleFocused)
                    TextField("Notes", text: $form.notes, axis: .vertical)
                        .lineLimit(1...8)
                        .foregroundStyle(.secondary)
                }

                Section {
                    Toggle("Due", isOn: $form.hasDue.animation())
                    if form.hasDue {
                        DatePicker("When", selection: $form.due)
                        HStack {
                            quickDay("Today", 0)
                            quickDay("Tomorrow", 1)
                            quickDay("Next Week", 7)
                        }
                        .buttonStyle(.bordered)
                        .font(.caption)
                    }
                    Toggle("Remind me", isOn: $form.hasRemind.animation())
                    if form.hasRemind {
                        DatePicker("At", selection: $form.remind)
                    }
                    Picker("Repeat", selection: repeatChoice) {
                        ForEach(RepeatChoice.allCases) { Text($0.title(form)).tag($0) }
                        if repeatChoice.wrappedValue == .custom { Text(form.repeatRule?.summary ?? "Custom").tag(RepeatChoice.custom) }
                    }
                }

                Section {
                    Picker("Priority", selection: $form.priority) {
                        ForEach(Priority.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Picker("Project", selection: $form.projectID) {
                        Text("None").tag(String?.none)
                        ForEach(store.openProjects) { p in Text(p.name).tag(String?.some(p.id)) }
                    }
                    NavigationLink {
                        PhoneTagPicker(selected: $form.tagIDs)
                    } label: {
                        LabeledContent("Tags", value: form.tagIDs.compactMap { store.tag($0)?.name }.joined(separator: ", ").ifEmpty("None"))
                    }
                }

                Section {
                    ForEach($form.steps) { $step in
                        HStack {
                            Button { step.done.toggle() } label: {
                                Image(systemName: step.done ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(step.done ? Color.green : Color.secondary)
                            }
                            .buttonStyle(.borderless)
                            TextField("Step", text: $step.text)
                                .strikethrough(step.done)
                        }
                    }
                    .onDelete { form.steps.remove(atOffsets: $0) }
                    .onMove { form.steps.move(fromOffsets: $0, toOffset: $1) }
                    HStack {
                        Image(systemName: "plus.circle").foregroundStyle(.secondary)
                        TextField("Add a small step", text: $newStep)
                            .submitLabel(.done)
                            .onSubmit(addStep)
                    }
                } header: {
                    Text("Steps")
                } footer: {
                    Text("Small steps make a big to-do easier to start. The next one shows in your lists.")
                }

                if form.conversationKey != nil {
                    Section {
                        Label(form.conversationTitle.ifEmpty("An email"), systemImage: "envelope")
                            .foregroundStyle(.secondary)
                    } header: {
                        Text("From an email")
                    } footer: {
                        if model.inbox.contains(where: { $0.id == form.conversationKey }) {
                            Text("It's in your Inbox.")
                        }
                    }
                }

                if existing != nil {
                    Section {
                        Button("Delete To-do", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .navigationTitle(existing == nil ? "New To-do" : "To-do")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(form.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .confirmationDialog("Delete this to-do?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let t = existing { store.delete(t) }
                    dismiss()
                }
            } message: {
                Text("It goes to Recently Deleted on your Mac, where you can get it back.")
            }
            .onAppear {
                guard !loaded else { return }
                loaded = true
                switch edit {
                case .new(let f): form = f; titleFocused = f.title.isEmpty
                case .edit(let t): form = TodoForm(t)
                }
            }
        }
    }

    private func quickDay(_ title: String, _ days: Int) -> some View {
        Button(title) {
            let cal = Calendar.current
            let day = cal.date(byAdding: .day, value: days, to: cal.startOfDay(for: Date()))!
            let time = cal.dateComponents([.hour, .minute], from: form.due)
            form.due = cal.date(bySettingHour: time.hour ?? 17, minute: time.minute ?? 0, second: 0, of: day) ?? form.due
        }
    }

    private func addStep() {
        let text = newStep.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        form.steps.append(TodoStep(text: text))
        newStep = ""
    }

    private func save() {
        addStep()
        if form.repeatRule != nil && !form.hasDue {
            // A repeating to-do needs a first date to count from.
            form.hasDue = true
        }
        if let t = existing { store.update(t, with: form) } else { store.add(form) }
        dismiss()
    }

    // Repeat: the same quick choices as the Mac. Anything fancier made on the Mac shows as it is.

    enum RepeatChoice: String, CaseIterable, Identifiable {
        case never, daily, otherDay, weekdays, weekly, monthly, custom
        var id: String { rawValue }
        static var allCases: [RepeatChoice] { [.never, .daily, .otherDay, .weekdays, .weekly, .monthly] }

        func title(_ f: TodoForm) -> String {
            let cal = Calendar.current
            switch self {
            case .never: return "Never"
            case .daily: return "Every day"
            case .otherDay: return "Every other day"
            case .weekdays: return "Weekdays"
            case .weekly: return "Every \(cal.weekdaySymbols[cal.component(.weekday, from: f.due) - 1])"
            case .monthly: return "Every month on the \(RepeatRule.ordinal(cal.component(.day, from: f.due)))"
            case .custom: return f.repeatRule?.summary ?? "Custom"
            }
        }

        func rule(_ f: TodoForm) -> RepeatRule? {
            let cal = Calendar.current
            switch self {
            case .never: return nil
            case .daily: return .everyNDays(1)
            case .otherDay: return .everyNDays(2, fromLastDone: true)
            case .weekdays: return .weekly([2, 3, 4, 5, 6])
            case .weekly: return .weekly([cal.component(.weekday, from: f.due)])
            case .monthly: return RepeatRule(kind: .monthlyDays, monthDays: [cal.component(.day, from: f.due)])
            case .custom: return f.repeatRule
            }
        }
    }

    private var repeatChoice: Binding<RepeatChoice> {
        Binding {
            guard let r = form.repeatRule else { return .never }
            return RepeatChoice.allCases.first { c in c != .never && c.rule(form).map { Self.same($0, r) } == true } ?? .custom
        } set: { choice in
            // Keep a fancier rule from the Mac as it is when you pick it again.
            if choice == .custom { return }
            form.repeatRule = choice.rule(form)
            if choice != .never && !form.hasDue { form.hasDue = true }
        }
    }

    /// The same repeat, whichever day it was set up on.
    private static func same(_ a: RepeatRule, _ b: RepeatRule) -> Bool {
        a.kind == b.kind && a.interval == b.interval && a.weekdays == b.weekdays && a.ordinals == b.ordinals
            && a.monthDays == b.monthDays && a.fromLastDone == b.fromLastDone
    }
}

/// Choosing tags for a to-do. (4.3) Or making a new one, which goes to your Mac with the next sync.
struct PhoneTagPicker: View {
    @Binding var selected: [String]
    @State private var store = PhoneTodos.shared
    @State private var newName = ""
    @FocusState private var typing: Bool

    var body: some View {
        List {
            Section {
                HStack {
                    Image(systemName: "plus.circle.fill").foregroundStyle(Color.accentColor)
                    TextField("New tag", text: $newName)
                        .focused($typing)
                        .submitLabel(.done)
                        .onSubmit(create)
                    if !newName.trimmingCharacters(in: .whitespaces).isEmpty {
                        Button("Add", action: create)
                    }
                }
            } footer: {
                if store.tags.isEmpty { Text("No tags yet. Type a name and tap Add. It's ticked for this to-do, and your Mac gets it too.") }
            }
            if !store.tags.isEmpty {
                Section {
                    ForEach(store.tags) { tag in
                        Button {
                            if selected.contains(tag.id) { selected.removeAll { $0 == tag.id } } else { selected.append(tag.id) }
                        } label: {
                            HStack {
                                Circle().fill(Color(hex: tag.colorHex)).frame(width: 10, height: 10)
                                Text(tag.name).foregroundStyle(Color.primary)
                                Spacer()
                                if selected.contains(tag.id) { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle("Tags")
    }

    private func create() {
        let n = newName.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        let t = store.createTag(n)
        if !selected.contains(t.id) { selected.append(t.id) }
        newName = ""
        typing = false
    }
}

extension String {
    /// The text, or something to show instead when it's empty.
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}

// MARK: - Settings → Sync

struct PhoneSyncSettings: View {
    @State private var sync = PhoneSync.shared
    @AppStorage(SyncAuth.dropboxKeyDefault) private var dropboxKey = ""
    @AppStorage(PhoneTodos.alertsKey) private var alerts = true
    @State private var working = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                Picker("Keep to-dos in step through", selection: Binding(get: { sync.service }, set: { sync.service = $0 })) {
                    ForEach(SyncService.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            } footer: {
                Text("Choose the same one as your Mac (Settings → Sync on the Mac). To-dos, tags and projects then match on both. Settings stay separate on each.")
            }

            if sync.service == .dropbox && !sync.connected {
                Section {
                    TextField("Dropbox app key", text: $dropboxKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                } footer: {
                    Text("The same key your Mac uses. Find it at dropbox.com/developers/apps → your app → App key. Type it here once.")
                }
            }

            if sync.service != .off {
                Section {
                    if sync.connected {
                        if let name = sync.accountName { LabeledContent("Account", value: name) }
                        LabeledContent("Last synced", value: sync.lastSync.map { $0.formatted(date: .omitted, time: .shortened) } ?? (sync.busy ? "Syncing…" : "Not yet"))
                        Button {
                            Task { await sync.syncNow() }
                        } label: {
                            HStack { Text("Sync Now"); if sync.busy { Spacer(); ProgressView() } }
                        }
                        .disabled(sync.busy)
                        Button("Disconnect", role: .destructive) { sync.disconnect() }
                    } else {
                        Button {
                            working = true
                            error = nil
                            Task {
                                do {
                                    if sync.service == .google { try await sync.connectGoogle() } else { try await sync.connectDropbox() }
                                } catch {
                                    if !PhoneSync.isCancel(error) { self.error = sync.describe(error) }
                                }
                                working = false
                            }
                        } label: {
                            HStack { Text("Connect \(sync.service.title)"); if working { Spacer(); ProgressView() } }
                        }
                        .disabled(working || (sync.service == .dropbox && dropboxKey.trimmingCharacters(in: .whitespaces).isEmpty))
                    }
                    if let e = error ?? sync.problem {
                        Text(e).font(.footnote).foregroundStyle(.orange)
                    }
                } footer: {
                    Text(sync.service == .google
                         ? "Sign in with the Google account your Mac syncs with. Pilot Mail can only see its own hidden folder there, none of your other files."
                         : "Sign in with the Dropbox account your Mac syncs with. Pilot Mail can only see its own app folder.")
                }

                if !sync.devices.isEmpty {
                    Section("Also syncing") {
                        ForEach(Array(sync.devices.enumerated()), id: \.offset) { _, d in
                            LabeledContent(d.name, value: d.written.formatted(.relative(presentation: .named)))
                        }
                    }
                }
            }

            Section {
                Toggle("Remind me on this iPhone", isOn: $alerts)
                    .onChange(of: alerts) { _, _ in PhoneTodos.shared.rescheduleAll() }
            } footer: {
                Text("To-do reminders and due times also pop up here, even when Pilot Mail is closed. Your Mac reminds you as usual too.")
            }
        }
        .navigationTitle("Sync")
        .navigationBarTitleDisplayMode(.inline)
    }
}
