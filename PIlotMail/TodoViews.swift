import SwiftUI

/// What the to-do editor starts with (a new to-do, or one you're editing).
struct TodoDraft: Identifiable {
    let id = UUID()
    var title: String
    var notes: String = ""
    var priority: Priority = .normal
    var due: Date?
    var remind: Date?
    var tagIDs: [String] = []
    var projectID: String?
    var conversation: Conversation?
    var message: MailMessage?
    var existing: TodoItem?
    var writing = false

    init(title: String, conversation: Conversation? = nil, message: MailMessage? = nil) {
        self.title = title
        self.conversation = conversation
        self.message = message
    }

    init(editing t: TodoItem) {
        title = t.title; notes = t.notes; priority = t.priority
        due = t.dueDate; remind = t.remindAt; tagIDs = t.tagIDs; projectID = t.projectID
        existing = t
    }
}

// MARK: - Editor

struct TodoEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let draft: TodoDraft

    @State private var title = ""
    @State private var notes = ""
    @State private var priority: Priority = .normal
    @State private var due: Date?
    @State private var remind: Date?
    @State private var tagIDs: [String] = []
    @State private var projectID: String?
    @State private var newTag = ""
    @State private var newTagColor = pilotPalette[1]

    var body: some View {
        Form {
            Section {
                HStack {
                    TextField("To-do", text: $title, axis: .vertical).font(.title3)
                    if draft.writing { ProgressView().controlSize(.small).help("Writing a suggestion on your Mac…") }
                }
                if let c = draft.conversation {
                    Label(c.title, systemImage: "envelope").font(.caption).foregroundStyle(.secondary)
                }
                if !TaskWriter.isAvailable && draft.existing == nil && draft.conversation != nil {
                    Text("Turn on Apple Intelligence in System Settings for smarter suggestions.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            Section {
                Picker("Priority", selection: $priority) {
                    ForEach(Priority.allCases) { Label($0.label, systemImage: $0.symbol).tag($0) }
                }
                .pickerStyle(.segmented)
                OptionalDateRow(label: "Due", icon: "flag", value: $due)
                OptionalDateRow(label: "Remind me", icon: "bell", value: $remind)
                Picker("Project", selection: $projectID) {
                    Text("None").tag(String?.none)
                    ForEach(model.projects) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            Section("Tags") {
                TagToggles(selected: $tagIDs)
                HStack {
                    Menu {
                        ForEach(pilotPalette, id: \.self) { hex in Button(colorName(hex)) { newTagColor = hex } }
                    } label: { Circle().fill(Color(hex: newTagColor)).frame(width: 12, height: 12) }
                        .menuStyle(.borderlessButton).fixedSize()
                    TextField("New tag", text: $newTag)
                        .onSubmit {
                            let n = newTag.trimmingCharacters(in: .whitespaces)
                            guard !n.isEmpty else { return }
                            let t = model.createTag(n, colorHex: newTagColor)
                            if !tagIDs.contains(t.id) { tagIDs.append(t.id) }
                            newTag = ""
                        }
                }
            }
            Section("Notes") {
                TextEditor(text: $notes).frame(minHeight: 70)
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 560)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            if draft.existing != nil {
                ToolbarItem(placement: .destructiveAction) {
                    Button("Delete", role: .destructive) { if let t = draft.existing { model.deleteTodo(t) }; dismiss() }
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(draft.existing == nil ? "Add to-do" : "Save") { save(); dismiss() }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || draft.writing)
                    .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .onAppear(perform: fill)
        .onChange(of: draft.writing) { if !draft.writing { title = draft.title; if notes.isEmpty { notes = draft.notes } } }
    }

    private func fill() {
        title = draft.writing ? "" : draft.title
        notes = draft.notes; priority = draft.priority
        due = draft.due; remind = draft.remind; tagIDs = draft.tagIDs
        projectID = draft.projectID ?? draft.conversation.flatMap { model.metas[$0.id]?.projectID }
    }

    private func save() {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let t = draft.existing {
            t.title = clean; t.notes = notes; t.priority = priority
            t.dueDate = due; t.remindAt = remind; t.tagIDs = tagIDs; t.projectID = projectID
            model.save()
            model.scheduleTodo(t)
        } else {
            model.addTodo(title: clean, notes: notes, priority: priority, due: due, remind: remind,
                          tagIDs: tagIDs, projectID: projectID, conversation: draft.conversation, message: draft.message)
        }
    }
}

/// A checkbox that turns a date on/off, plus a date picker and quick presets.
struct OptionalDateRow: View {
    let label: String
    let icon: String
    @Binding var value: Date?
    @State private var showCalendar = false

    var body: some View {
        HStack(spacing: 8) {
            Toggle(isOn: Binding(get: { value != nil }, set: { value = $0 ? QuickTimes.morning(daysAhead: 1) : nil })) {
                Label(label, systemImage: icon)
            }
            .frame(width: TodoLayout.labelWidth, alignment: .leading)   // same label column on every row
            if let v = value {
                // Our own calendar pop-up: it closes as soon as you click a day,
                // and can't get left behind when the to-do moves to another list.
                Button { showCalendar.toggle() } label: {
                    Label(v.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().year()), systemImage: "calendar")
                }
                .popover(isPresented: $showCalendar, arrowEdge: .bottom) {
                    DatePicker("", selection: Binding(
                        get: { value ?? Date() },
                        set: { new in
                            // Keep the time of day; only the day changes here.
                            let cal = Calendar.current
                            let old = value ?? new
                            let t = cal.dateComponents([.hour, .minute], from: old)
                            value = cal.date(bySettingHour: t.hour ?? 9, minute: t.minute ?? 0, second: 0, of: new) ?? new
                            showCalendar = false
                        }), displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                        .padding(10)
                }
                DatePicker("", selection: Binding(get: { value ?? Date() }, set: { value = $0 }), displayedComponents: .hourAndMinute)
                    .datePickerStyle(.stepperField)
                    .labelsHidden()
                    .fixedSize()
                Menu("Quick") {
                    ForEach(QuickTimes.all, id: \.name) { qt in Button(qt.name) { value = qt.date } }
                }
                .fixedSize()
            }
            Spacer(minLength: 0)
        }
        .onDisappear { showCalendar = false }
    }
}

struct TagToggles: View {
    @Environment(AppModel.self) private var model
    @Binding var selected: [String]

    var body: some View {
        if model.tags.isEmpty {
            Text("No tags yet. Type one below and press Return.").font(.caption).foregroundStyle(.secondary)
        } else {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(model.tags) { t in
                    let on = selected.contains(t.id)
                    Button {
                        if on { selected.removeAll { $0 == t.id } } else { selected.append(t.id) }
                    } label: {
                        Label(t.name, systemImage: on ? "tag.fill" : "tag")
                            .font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color(hex: t.colorHex).opacity(on ? 0.25 : 0.08), in: Capsule())
                            .foregroundStyle(Color(hex: t.colorHex))
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

// MARK: - A to-do row (used in the dashboard and the thread panel)

/// Click a to-do to open it right there in the list: due date, reminder, priority, project, tags and notes.
/// Click again (or the chevron) to close it. Right-click still works too.
struct TodoRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem
    var showThread = true
    let edit: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Button { model.toggleDone(todo) } label: {
                    Image(systemName: todo.done ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(todo.done ? .green : .secondary)
                }
                .buttonStyle(.plain)
                .help(todo.done ? "Mark not done" : "Mark done")

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        PriorityBadge(priority: todo.priority)
                        Text(todo.title).strikethrough(todo.done).foregroundStyle(todo.done ? .secondary : .primary)
                            .lineLimit(expanded ? nil : 3)
                    }
                    HStack(spacing: 4) {
                        if DayRhythm.shared.isPicked(todo.id) && !todo.done {
                            Chip(text: "Today", color: .orange, icon: "sun.max.fill")
                        }
                        if let rule = todo.repeatRule, !todo.done {
                            Chip(text: rule.summary, color: .purple, icon: "repeat")
                        }
                        if let d = todo.dueDate {
                            if todo.needsNewDate {
                                Chip(text: "Needs a new date", color: .brown, icon: "calendar.badge.clock")
                            } else {
                                Chip(text: "Due \(d.formatted(date: .abbreviated, time: .shortened))",
                                     color: .orange, icon: "flag.fill")
                            }
                        } else if !expanded && !todo.done {
                            Text("No due date · click to add").font(.caption2).foregroundStyle(.tertiary)
                        }
                        if let r = todo.remindAt, r > Date(), !todo.done {
                            Chip(text: r.formatted(date: .abbreviated, time: .shortened), color: .blue, icon: "bell.fill")
                        }
                        if let p = model.project(todo.projectID) {
                            Chip(text: p.name, color: Color(hex: p.colorHex), icon: "folder.fill")
                        }
                        ForEach(todo.tagIDs, id: \.self) { id in
                            if let t = model.tag(id) { Chip(text: t.name, color: Color(hex: t.colorHex), icon: "tag.fill") }
                        }
                    }
                    if !todo.resumeNote.isEmpty && !todo.done {
                        Label(todo.resumeNote, systemImage: "bookmark.fill")
                            .font(.caption).foregroundStyle(.orange).lineLimit(2)
                            .help("Where you left off")
                    }
                    if !expanded { StepsSummary(todo: todo) }
                    if showThread && !todo.conversationTitle.isEmpty {
                        Button { model.open(todo) } label: {
                            Label("Open email: \(todo.conversationTitle)", systemImage: "envelope").font(.caption).lineLimit(1)
                        }
                        .buttonStyle(.link)
                    }
                    if !todo.notes.isEmpty && !expanded {
                        Text(todo.notes).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption.bold())
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .padding(.top, 4)
            }
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } }

            if expanded {
                TodoInlineEditor(todo: todo, openFullEditor: edit)
                    .padding(.leading, 30)
                    .transition(.opacity)
            }
        }
        .opacity(todo.done && !expanded ? 0.5 : 1)
        .contextMenu {
            Button(expanded ? "Close" : "Open") { expanded.toggle() }
            Button("Edit in window…", action: edit)
            if !todo.done {
                Button("Focus on This") { PilotFocus.shared.open(.todo, todo: todo) }
                Button("Start Focus Timer") { PilotFocus.shared.startFocus(todo: todo) }
                Button("Where Was I…") { PilotFocus.shared.askResumeFor = todo.id }
                Button("Break It Down") {
                    expanded = true
                    Task { await StepHelper.shared.breakDown(todo, model: model) }
                }
                .disabled(!TaskWriter.isAvailable)
                Button(DayRhythm.shared.isPicked(todo.id) ? "Remove from Today's Picks" : "Pick for Today") {
                    DayRhythm.shared.togglePick(todo.id)
                }
                .disabled(!DayRhythm.shared.isPicked(todo.id) && DayRhythm.shared.picks.count >= 3)
            }
            Divider()
            Menu("Priority") { ForEach(Priority.allCases) { p in Button(p.label) { todo.priority = p; model.save() } } }
            Menu("Due") {
                ForEach(QuickTimes.all, id: \.name) { qt in Button(qt.name) { todo.dueDate = qt.date; model.save(); model.scheduleTodo(todo) } }
                Button("No due date") { todo.dueDate = nil; model.save(); model.scheduleTodo(todo) }
            }
            Divider()
            Button("Delete", role: .destructive) { model.deleteTodo(todo) }
        }
    }
}

/// The fields shown when you click a to-do open. Changes save as you make them.
struct TodoInlineEditor: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem
    let openFullEditor: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Title", text: $todo.title, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.save() }

            HStack(spacing: 10) {
                Text("Priority").font(.caption).foregroundStyle(.secondary).padding(.leading, 20).frame(width: TodoLayout.labelWidth, alignment: .leading)
                Picker("", selection: Binding(get: { todo.priority }, set: { todo.priority = $0; model.save() })) {
                    ForEach(Priority.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 200)
            }

            OptionalDateRow(label: "Due", icon: "flag", value: Binding(
                get: { todo.dueDate },
                set: { todo.dueDate = $0; model.save(); model.scheduleTodo(todo) }))
            TodoRepeatRow(todo: todo)
            OptionalDateRow(label: "Remind me", icon: "bell", value: Binding(
                get: { todo.remindAt },
                set: { todo.remindAt = $0; model.save(); model.scheduleTodo(todo) }))

            HStack(spacing: 10) {
                Text("Project").font(.caption).foregroundStyle(.secondary).padding(.leading, 20).frame(width: TodoLayout.labelWidth, alignment: .leading)
                Picker("", selection: Binding(get: { todo.projectID }, set: { todo.projectID = $0; model.save() })) {
                    Text("None").tag(String?.none)
                    ForEach(model.projects.filter { !$0.archived }) { Text($0.name).tag(Optional($0.id)) }
                }
                .labelsHidden()
                .frame(width: 200)
            }

            TagToggles(selected: Binding(get: { todo.tagIDs }, set: { todo.tagIDs = $0; model.save() }))

            StepsEditor(todo: todo)
                .padding(8)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))

            if todo.conversationKey != nil {
                HStack(spacing: 8) {
                    Button { model.open(todo) } label: { Label("Open the email", systemImage: "envelope.open") }
                    if EmailNotes.shared.working.contains(todo.id) {
                        ProgressView().controlSize(.small)
                        Text("Adding the email's summary to the notes…").font(.caption).foregroundStyle(.secondary)
                    } else if !EmailNotes.shared.hasEmailNotes(todo) {
                        Button { Task { await EmailNotes.shared.fill(todo, model: model) } } label: {
                            Label("Add email summary to notes", systemImage: "text.badge.plus")
                        }
                    }
                }
                .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Notes").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $todo.notes)
                    .frame(minHeight: 60, maxHeight: 140)
                    .scrollContentBackground(.hidden)
                    .padding(4)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    .onChange(of: todo.notes) { model.save() }
            }

            HStack(spacing: 12) {
                Button("More options…", action: openFullEditor).controlSize(.small)
                Button("Delete", role: .destructive) { model.deleteTodo(todo) }.controlSize(.small)
                Spacer(minLength: 0)
            }
        }
        .frame(maxWidth: TodoLayout.maxWidth, alignment: .leading)
        .padding(10)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct PriorityBadge: View {
    let priority: Priority
    var body: some View {
        switch priority {
        case .high: Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red).help("High priority")
        case .low: Image(systemName: "arrow.down.circle").foregroundStyle(.secondary).help("Low priority")
        case .normal: EmptyView()
        }
    }
}

// MARK: - Right-hand panel: this conversation's to-dos

struct ThreadTodos: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    @State private var quick = ""
    @State private var editing: TodoDraft?
    @State private var meta: ConversationMeta?

    var body: some View {
        let list = model.allTodos(for: conversation.id)
        VStack(alignment: .leading, spacing: 10) {
            Text("To-dos for this conversation").font(.headline)
            HStack {
                TextField("Add a to-do and press Return", text: $quick)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        let t = quick.trimmingCharacters(in: .whitespaces)
                        if !t.isEmpty { model.addTodo(title: t, conversation: conversation) }
                        quick = ""
                    }
            }
            if list.isEmpty {
                Text("None yet. Use “Add to-do from this email” on any message, or type one above.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            List {
                ForEach(list) { t in
                    TodoRow(todo: t, showThread: false) { editing = TodoDraft(editing: t) }
                }
            }
            .listStyle(.plain)

            if let m = meta {
                NotesBox(meta: m)
            }
        }
        .padding(12)
        .sheet(item: $editing) { TodoEditor(draft: $0) }
        .task(id: conversation.id) { meta = model.meta(conversation) }
    }
}

struct NotesBox: View {
    @Environment(AppModel.self) private var model
    @Bindable var meta: ConversationMeta
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("Conversation notes", systemImage: "note.text").font(.subheadline)
            TextEditor(text: $meta.notes)
                .frame(height: 110)
                .scrollContentBackground(.hidden)
                .padding(4)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                .onChange(of: meta.notes) { model.save() }
        }
    }
}

// MARK: - Master to-do dashboard

enum TodoGrouping: String, CaseIterable, Identifiable {
    case none = "No grouping", thread = "Conversation", project = "Project", tag = "Tag", priority = "Priority", due = "Due date"
    var id: String { rawValue }
}
enum TodoSort: String, CaseIterable, Identifiable {
    case added = "Date added", due = "Due date", priority = "Priority", title = "Title"
    var id: String { rawValue }
}

struct TodoDashboard: View {
    @Environment(AppModel.self) private var model
    let projectID: String?
    let tagID: String?
    @AppStorage("todoGrouping") private var grouping: TodoGrouping = .due
    @AppStorage("todoSort") private var sort: TodoSort = .due
    @AppStorage("hideDoneTodos") private var hideDone = false
    @State private var filter = ""
    @State private var quick = ""
    @State private var editing: TodoDraft?
    @State private var page: TodoPage = .open
    @State private var justCleared: Int?

    enum TodoPage: Hashable { case open, completed, deleted }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.largeTitle.bold())
                    if page == .open {
                        Text("\(filtered.filter { !$0.done }.count) open").foregroundStyle(.secondary)
                    }
                    Spacer()
                    if page == .open { stats }
                }
                // To-dos / Completed / Recently Deleted live together here.
                Picker("", selection: $page) {
                    Text("To-dos").tag(TodoPage.open)
                    Text("Completed (\(completedCount))").tag(TodoPage.completed)
                    Text("Recently Deleted (\(deletedCount))").tag(TodoPage.deleted)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 460)

                if page == .open { openControls }
            }
            .padding(16)

            if let n = justCleared, page == .open {
                HStack {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Moved \(n) finished item\(n == 1 ? "" : "s") to Completed.")
                    Button("View") { page = .completed; justCleared = nil }.buttonStyle(.link)
                    Spacer()
                    Button { justCleared = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                }
                .font(.callout)
                .padding(.horizontal, 16).padding(.vertical, 6)
                .background(Color.green.opacity(0.1))
            }
            Divider()

            if page == .open { TodayRoutinesStrip(); DoneTodayStrip(); Divider() }

            switch page {
            case .open: openList
            case .completed: ArchiveView(fixedTab: .completed)
            case .deleted: ArchiveView(fixedTab: .deleted)
            }
        }
        .sheet(item: $editing) { TodoEditor(draft: $0) }
    }

    private var completedCount: Int {
        model.todos.filter { $0.clearedAt != nil && $0.deletedAt == nil }.count
            + model.completedEvents.values.filter { $0.clearedAt != nil }.count
    }
    private var deletedCount: Int { model.todos.filter { $0.deletedAt != nil }.count }

    private var openControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("Quick add: type a to-do and press Return", text: $quick)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        let t = quick.trimmingCharacters(in: .whitespaces)
                        if !t.isEmpty { model.addTodo(title: t, tagIDs: tagID.map { [$0] } ?? [], projectID: projectID) }
                        quick = ""
                    }
                Button { editing = { var d = TodoDraft(title: ""); d.projectID = projectID; d.tagIDs = tagID.map { [$0] } ?? []; return d }() } label: {
                    Label("New to-do", systemImage: "plus")
                }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            // One row when there's room; two rows in a narrow window, so nothing gets squished.
            ViewThatFits(in: .horizontal) {
                HStack { listOptions; Spacer(); filterField }
                VStack(alignment: .leading, spacing: 8) {
                    HStack { listOptions }
                    filterField
                }
            }
        }
    }

    @ViewBuilder private var listOptions: some View {
        Picker("Group", selection: $grouping) { ForEach(TodoGrouping.allCases) { Text($0.rawValue).tag($0) } }
            .fixedSize()
        Picker("Sort", selection: $sort) { ForEach(TodoSort.allCases) { Text($0.rawValue).tag($0) } }
            .fixedSize()
        Toggle("Hide done", isOn: $hideDone).toggleStyle(.checkbox)
            .fixedSize()
            .help("Done to-dos stay crossed out until you clear them. Tick this to hide them for now.")
        Button {
            let n = model.completedToClear
            model.clearCompleted()
            justCleared = n
        } label: { Label("Clear completed (\(model.completedToClear))", systemImage: "checkmark.circle.badge.xmark") }
            .fixedSize()
            .disabled(model.completedToClear == 0)
            .help("Moves crossed-out items to Completed, where you can look back or restore them")
    }

    private var filterField: some View {
        TextField("Filter (AND, OR, NOT)", text: $filter).textFieldStyle(.roundedBorder).frame(minWidth: 160, maxWidth: 220)
    }

    @ViewBuilder private var openList: some View {
        // To-dos from earlier days sit calmly in their own card instead of a red "Overdue" pile.
        let late = filtered.filter(\.needsNewDate)
        let rest = filtered.filter { !$0.needsNewDate }
        let groups = grouped(rest)
        VStack(spacing: 0) {
            NeedsNewDateCard(items: late)
            if rest.isEmpty {
                ContentUnavailableView(late.isEmpty ? "No to-dos here" : "Nothing else planned",
                                       systemImage: "checkmark.seal",
                                       description: Text(late.isEmpty ? "Add one above, or from any email with “Add to-do from this email”." : "Give the ones above a new date when you're ready."))
            } else {
                List {
                    ForEach(groups, id: \.title) { g in
                        Section {
                            ForEach(g.items) { t in TodoRow(todo: t) { editing = TodoDraft(editing: t) } }
                        } header: {
                            HStack {
                                if let c = g.color { Circle().fill(c).frame(width: 8, height: 8) }
                                Text(g.title)
                                Text("\(g.items.count)").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .listStyle(.inset)
                .themedBackground()
            }
        }
    }


    private var title: String {
        if let p = model.project(projectID) { return p.name }
        if let t = tagID.flatMap({ model.tag($0) }) { return "#\(t.name)" }
        return "All to-dos"
    }

    private var stats: some View {
        let open = filtered.filter { !$0.done }
        return HStack(spacing: 12) {
            Label("\(open.filter(\.needsNewDate).count) need a new date", systemImage: "calendar.badge.clock").foregroundStyle(.brown)
            Label("\(open.filter { $0.dueDate.map(Calendar.current.isDateInToday) ?? false }.count) today", systemImage: "sun.max").foregroundStyle(.orange)
            Label("\(open.filter { $0.priority == .high }.count) high", systemImage: "exclamationmark.circle").foregroundStyle(.pink)
        }
        .font(.callout)
    }

    private var filtered: [TodoItem] {
        var list = model.liveTodos
        if let projectID { list = list.filter { $0.projectID == projectID } }
        if let tagID { list = list.filter { $0.tagIDs.contains(tagID) } }
        if hideDone { list = list.filter { !$0.done } }
        if let expr = SearchExpr.parse(filter) {
            list = list.filter { t in
                let tagNames = t.tagIDs.compactMap { model.tag($0)?.name }.joined(separator: " ")
                return expr.matches("\(t.title) \(t.notes) \(t.conversationTitle) \(tagNames) \(model.project(t.projectID)?.name ?? "")")
            }
        }
        return sorted(list)
    }

    private func sorted(_ list: [TodoItem]) -> [TodoItem] {
        switch sort {
        case .added: return list.sorted { $0.createdAt > $1.createdAt }
        case .due: return list.sorted { ($0.dueDate ?? .distantFuture, -$0.priorityRaw) < ($1.dueDate ?? .distantFuture, -$1.priorityRaw) }
        case .priority: return list.sorted { (-$0.priorityRaw, $0.dueDate ?? .distantFuture) < (-$1.priorityRaw, $1.dueDate ?? .distantFuture) }
        case .title: return list.sorted { $0.title.lowercased() < $1.title.lowercased() }
        }
    }

    private struct TodoGroup { let title: String; let color: Color?; var items: [TodoItem] }

    private func grouped(_ list: [TodoItem]) -> [TodoGroup] {
        var order: [String] = []
        var dict: [String: TodoGroup] = [:]
        func add(_ key: String, _ color: Color?, _ t: TodoItem) {
            if dict[key] == nil { order.append(key); dict[key] = TodoGroup(title: key, color: color, items: []) }
            dict[key]!.items.append(t)
        }
        for t in list {
            switch grouping {
            case .none: add("To-dos", nil, t)
            case .thread: add(t.conversationTitle.isEmpty ? "Not from an email" : t.conversationTitle, nil, t)
            case .project:
                let p = model.project(t.projectID)
                add(p?.name ?? "No project", p.map { Color(hex: $0.colorHex) }, t)
            case .tag:
                if t.tagIDs.isEmpty { add("No tag", nil, t) }
                for id in t.tagIDs { if let tag = model.tag(id) { add(tag.name, Color(hex: tag.colorHex), t) } }
            case .priority: add("\(t.priority.label) priority", t.priority == .high ? .red : nil, t)
            case .due:
                guard let d = t.dueDate else { add("No due date", nil, t); continue }
                if t.needsNewDate { add("Needs a new date", .brown, t) }
                else { add(model.dayTitle(d), nil, t) }
            }
        }
        var groups = order.compactMap { dict[$0] }
        if grouping == .priority { groups.sort { $0.title < $1.title } ; groups = groups.sorted { rank($0.title) < rank($1.title) } }
        if grouping == .due { groups.sort { ($0.title == "Needs a new date" ? 0 : $0.title == "No due date" ? 2 : 1) < ($1.title == "Needs a new date" ? 0 : $1.title == "No due date" ? 2 : 1) } }
        return groups
    }

    private func rank(_ title: String) -> Int { title.hasPrefix("High") ? 0 : title.hasPrefix("Normal") ? 1 : 2 }
}

/// Keeps to-do editors compact: one label column, controls right next to their labels,
/// and a sensible maximum width so nothing drifts off to the far edge of a wide window.
enum TodoLayout {
    static let labelWidth: CGFloat = 120
    static let maxWidth: CGFloat = 640
}
