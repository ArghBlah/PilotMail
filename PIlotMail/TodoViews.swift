import SwiftUI
import AppKit

/// What the to-do editor starts with (a new to-do, or one you're editing).
struct TodoDraft: Identifiable {
    let id = UUID()
    var title: String
    var notes: String = ""
    var priority: Priority = .normal
    var due: Date?
    var remind: Date?
    var repeatRule: RepeatRule?
    var tagIDs: [String] = []
    var projectID: String?
    var conversation: Conversation?
    var message: MailMessage?
    var existing: TodoItem?
    var writing = false
    /// (5.3) Notes written from the email while the editor is open.
    var writingNotes = false
    var emailNotes = ""

    init(title: String, conversation: Conversation? = nil, message: MailMessage? = nil) {
        self.title = title
        self.conversation = conversation
        self.message = message
    }

    init(editing t: TodoItem) {
        title = t.title; notes = t.notes; priority = t.priority
        due = t.dueDate; remind = t.remindAt; repeatRule = t.repeatRule
        tagIDs = t.tagIDs; projectID = t.projectID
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
    @State private var repeatRule: RepeatRule?
    @State private var showCustomRepeat = false
    @State private var customRepeatDraft = RepeatRule()
    @State private var tagIDs: [String] = []
    @State private var projectID: String?
    @State private var newTag = ""
    @State private var newTagColor = pilotPalette[1]
    // Steps you can make (and edit) before the to-do exists.
    @State private var steps: [TodoStep] = []
    @State private var newStep = ""
    @State private var breaking = false
    @State private var breakMessage: String?
    @FocusState private var titleFocused: Bool

    var body: some View {
        Form {
            Section {
                HStack(alignment: .firstTextBaseline) {
                    // No label beside it: in a Mac form that pushes the text to the right edge.
                    TextField("", text: $title, prompt: Text("What needs doing?"), axis: .vertical)
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .multilineTextAlignment(.leading)
                        .font(.title3)
                        .focused($titleFocused)
                        .frame(maxWidth: .infinity, alignment: .leading)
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
                // (4.8.4) Not a system segmented control: inside this form those froze the app, like Block time did.
                LabeledContent("Priority") {
                    PilotSegments(selection: $priority, options: Priority.allCases.map { ($0, $0.label) }).fixedSize()
                }
                OptionalDateRow(label: "Due", icon: "flag", value: $due)
                OptionalDateRow(label: "Remind me", icon: "bell", value: $remind)
                LabeledContent {
                    HStack(spacing: 8) {
                        Menu(repeatRule?.summary ?? "Never") {
                            Button("Never") { setRepeat(nil) }
                            Divider()
                            Button("Every day") { setRepeat(.daily) }
                            Button("Every other day") { setRepeat(.everyNDays(2, fromLastDone: true)) }
                            Button("Weekdays (Mon–Fri)") { setRepeat(.weekly([2, 3, 4, 5, 6])) }
                            Menu("Every week on…") {
                                ForEach([1, 2, 3, 4, 5, 6, 7], id: \.self) { wd in
                                    Button("Every \(Calendar.current.weekdaySymbols[wd - 1])") {
                                        setRepeat(.weekly([wd]))
                                    }
                                }
                            }
                            Button("Every month on the \(RepeatRule.ordinal(Calendar.current.component(.day, from: due ?? Date())))") {
                                let dom = Calendar.current.component(.day, from: due ?? Date())
                                setRepeat(RepeatRule(kind: .monthlyDays, monthDays: [dom]))
                            }
                            Divider()
                            Button("Custom…") {
                                let wd = Calendar.current.component(.weekday, from: due ?? Date())
                                customRepeatDraft = repeatRule ?? .weekly([wd])
                                showCustomRepeat = true
                            }
                        }
                        .fixedSize()
                        if repeatRule != nil {
                            Button("End Repeat") {
                                setRepeat(nil)
                            }
                            .controlSize(.small)
                            .buttonStyle(.bordered)
                        }
                    }
                } label: {
                    Label("Repeat", systemImage: "repeat")
                }
                if repeatRule != nil {
                    Text("Ongoing — when you tick it off, the next occurrence appears automatically until you click End Repeat.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Picker("Project", selection: $projectID) {
                    Text("None").tag(String?.none)
                    ForEach(model.projects) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            if draft.existing == nil {
                Section {
                    draftSteps
                } header: {
                    HStack {
                        Text("Steps")
                        Spacer()
                        if breaking {
                            ProgressView().controlSize(.small)
                            Text("Breaking it down…").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Button { Task { await breakDown() } } label: {
                                Label(steps.isEmpty ? "Break it down" : "Suggest more", systemImage: "sparkles")
                            }
                            .controlSize(.small)
                            .disabled(!TaskWriter.isAvailable || title.trimmingCharacters(in: .whitespaces).isEmpty || draft.writing)
                            .help(TaskWriter.isAvailable
                                  ? "Apple Intelligence suggests small first steps, using the email too. Edit them before you add the to-do."
                                  : "Apple Intelligence isn't available on this Mac. You can still add steps yourself.")
                        }
                    }
                }
            }
            Section("Tags") {
                TagToggles(selected: $tagIDs, canCreate: false)      // the box below makes new ones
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
            Section {
                TextEditor(text: $notes).frame(minHeight: draft.conversation != nil ? 150 : 70)
            } header: {
                HStack {
                    Text("Notes")
                    Spacer()
                    if draft.writingNotes {
                        ProgressView().controlSize(.small)
                        Text("Writing notes from the email…").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: draft.existing == nil ? 680 : 560)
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
        .onAppear {
            fill()
            if draft.existing == nil { DispatchQueue.main.async { titleFocused = true } }
        }
        .onChange(of: draft.writing) { if !draft.writing { title = draft.title; if notes.isEmpty { notes = draft.notes } } }
        // (5.3) The email notes go below anything you've typed meanwhile.
        .onChange(of: draft.writingNotes) {
            guard !draft.writingNotes, !draft.emailNotes.isEmpty, !notes.contains(EmailNotes.marker) else { return }
            let mine = notes.trimmingCharacters(in: .whitespacesAndNewlines)
            notes = mine.isEmpty ? draft.emailNotes : mine + "\n\n" + draft.emailNotes
        }
        .sheet(isPresented: $showCustomRepeat) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Custom Repeat").font(.headline)
                Form { RepeatRuleEditor(rule: $customRepeatDraft) }.formStyle(.grouped)
                Text("When you tick this to-do off, the next one appears automatically.").font(.caption).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { showCustomRepeat = false }
                    Button("Save") {
                        setRepeat(customRepeatDraft)
                        showCustomRepeat = false
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(20)
            .frame(width: 520, height: 480)
        }
    }

    // MARK: Steps before the to-do exists

    @ViewBuilder private var draftSteps: some View {
        if let breakMessage {
            Text(breakMessage).font(.caption).foregroundStyle(.orange)
        }
        ForEach(steps) { s in
            DraftStepRow(step: s,
                         onChange: { new in if let i = steps.firstIndex(where: { $0.id == s.id }) { steps[i].text = new } },
                         onDelete: { steps.removeAll { $0.id == s.id } },
                         onMove: { by in
                             guard let i = steps.firstIndex(where: { $0.id == s.id }) else { return }
                             let j = i + by
                             if j >= 0 && j < steps.count { steps.swapAt(i, j) }
                         })
        }
        HStack(spacing: 6) {
            Image(systemName: "plus").foregroundStyle(.secondary).font(.caption)
            TextField("", text: $newStep, prompt: Text(steps.isEmpty ? "Add a first step…" : "Add a step…"))
                .labelsHidden()
                .textFieldStyle(.plain)
                .onSubmit {
                    let t = newStep.trimmingCharacters(in: .whitespaces)
                    guard !t.isEmpty else { return }
                    steps.append(TodoStep(text: t))
                    newStep = ""
                }
        }
    }

    private func breakDown() async {
        breaking = true
        breakMessage = nil
        defer { breaking = false }
        var context = ""
        if let m = draft.message ?? draft.conversation.flatMap({ c in model.messageCache[c.id]?.last }) {
            context = EmailNotes.withoutQuotedReplies(MIME.plainText(m.html))
        }
        guard let lines = await TaskWriter.breakDown(title: title, notes: notes, context: context) else {
            breakMessage = "Couldn't come up with steps this time. Try again, or add a few words to the notes first."
            return
        }
        let have = Set(steps.map { $0.text.lowercased() })
        steps += lines.filter { !have.contains($0.lowercased()) }.map { TodoStep(text: $0) }
    }

    private func setRepeat(_ rule: RepeatRule?) {
        var r = rule
        let base = due ?? Date()
        r?.anchor = Calendar.current.startOfDay(for: base)
        repeatRule = r
        if let r, due == nil {
            due = r.next(onOrAfter: Date()).flatMap {
                Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: $0)
            }
        }
    }

    private func fill() {
        title = draft.writing ? "" : draft.title
        notes = draft.notes; priority = draft.priority
        due = draft.due; remind = draft.remind; repeatRule = draft.repeatRule; tagIDs = draft.tagIDs
        projectID = draft.projectID ?? draft.conversation.flatMap { model.metas[$0.id]?.projectID }
    }

    private func save() {
        let clean = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if let t = draft.existing {
            t.title = clean; t.notes = notes; t.priority = priority
            t.dueDate = due; t.remindAt = remind; t.repeatRule = repeatRule
            t.tagIDs = tagIDs; t.projectID = projectID
            model.save()
            model.scheduleTodo(t)
        } else {
            let t = model.addTodo(title: clean, notes: notes, priority: priority, due: due, remind: remind,
                                  tagIDs: tagIDs, projectID: projectID, conversation: draft.conversation, message: draft.message)
            var changed = false
            if let repeatRule {
                t.repeatRule = repeatRule
                changed = true
            }
            if !steps.isEmpty {
                t.steps = steps
                changed = true
            }
            if changed {
                model.save()
                model.scheduleTodo(t)
            }
        }
    }
}

/// One step in the new to-do window: double-click (or ··· → Edit) to change it.
private struct DraftStepRow: View {
    let step: TodoStep
    let onChange: (String) -> Void
    let onDelete: () -> Void
    let onMove: (Int) -> Void
    @State private var editing = false
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "square").foregroundStyle(.secondary)
            if editing {
                TextField("", text: $text, axis: .vertical)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit(commit)
                    .onExitCommand { editing = false }
                    .onChange(of: focused) { if !focused { commit() } }
            } else {
                Text(step.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { start() }
                    .help("Double-click to edit")
            }
            Menu {
                Button("Edit") { start() }
                Button("Move up") { onMove(-1) }
                Button("Move down") { onMove(1) }
                Divider()
                Button("Delete step", role: .destructive, action: onDelete)
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .opacity(0.6)
        }
    }

    private func start() {
        text = step.text
        editing = true
        DispatchQueue.main.async { focused = true }
    }

    private func commit() {
        guard editing else { return }
        editing = false
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { onDelete() } else if t != step.text { onChange(t) }
    }
}

/// A checkbox that turns a date on/off, plus a date picker and quick presets.
struct OptionalDateRow: View {
    let label: String
    let icon: String
    @Binding var value: Date?
    @State private var showCalendar = false

    var body: some View {
        TodoFieldRow(indent: 0) {
            Toggle(isOn: Binding(get: { value != nil }, set: { value = $0 ? QuickTimes.morning(daysAhead: 1) : nil })) {
                Label(label, systemImage: icon)
            }
        } controls: {
            if let v = value {
                // Our own calendar pop-up: it closes as soon as you click a day,
                // and can't get left behind when the to-do moves to another list.
                Button { showCalendar.toggle() } label: {
                    Label(dayText(v), systemImage: "calendar")
                }
                .fixedSize()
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
        }
        .onDisappear { showCalendar = false }
    }

    /// "Tue, Nov 24" this year, "Tue, Nov 24, 2027" otherwise (shorter, so it fits more often).
    private func dayText(_ d: Date) -> String {
        let base = Date.FormatStyle.dateTime.weekday(.abbreviated).month(.abbreviated).day()
        return Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year) ? d.formatted(base) : d.formatted(base.year())
    }
}

struct TagToggles: View {
    @Environment(AppModel.self) private var model
    @Binding var selected: [String]
    /// (7.9) A "New tag" chip at the end makes one on the spot (and ticks it). Off where there's already a box for it.
    var canCreate = true
    @State private var adding = false
    @State private var name = ""
    @FocusState private var nameFocused: Bool

    var body: some View {
        if model.tags.isEmpty && !canCreate {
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
                if canCreate { newTagChip }
            }
        }
    }

    @ViewBuilder private var newTagChip: some View {
        if adding {
            TextField("Tag name", text: $name)
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .frame(width: 110)
                .focused($nameFocused)
                .onSubmit(create)
                .onExitCommand { adding = false; name = "" }      // Esc: never mind
                .onChange(of: nameFocused) { _, now in if !now { create() } }
        } else {
            Button {
                adding = true
                DispatchQueue.main.async { nameFocused = true }
            } label: {
                Label("New tag", systemImage: "plus")
                    .font(.caption)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(.quaternary, in: Capsule())
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Make a new tag and add it here")
        }
    }

    /// Makes the tag (or finds one with that name already) and ticks it.
    private func create() {
        let n = name.trimmingCharacters(in: .whitespaces)
        name = ""
        adding = false
        guard !n.isEmpty else { return }
        let t = model.createTag(n, colorHex: pilotPalette[(model.tags.count + 3) % pilotPalette.count])
        if !selected.contains(t.id) { selected.append(t.id) }
    }
}

// MARK: - A to-do row (used in the dashboard and the thread panel)

/// Click a to-do to open it right there in the list: due date, reminder, priority, project, tags and notes.
/// Click again (or the chevron) to close it. Right-click still works too.
struct TodoRow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.todoCompact) private var compact
    @Bindable var todo: TodoItem
    var showThread = true
    let edit: () -> Void
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                // Modern: the tick bounces, the trackpad taps, and the row settles into its new place.
                Button { withPilotAnimation { model.toggleDone(todo) } } label: {
                    Image(systemName: todo.done ? "checkmark.circle.fill" : "circle")
                        .font(.title3).foregroundStyle(todo.done ? .green : .secondary)
                        .pilotBounce(todo.done)
                }
                .buttonStyle(.plain)
                .pilotFeedback(todo.done)
                .help(todo.done ? "Mark not done" : "Mark done")

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        PriorityBadge(priority: todo.priority)
                        Text(todo.title).strikethrough(todo.done).foregroundStyle(todo.done ? .secondary : .primary)
                            .lineLimit(expanded ? nil : 3)
                            .pilotAnimation(todo.done)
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
                        if let s = todo.blockStart, let e = todo.blockEnd, e > Date(), !todo.done {
                            Chip(text: "Blocked \(blockText(s))", color: .teal, icon: "calendar.badge.checkmark")
                        }
                        if let p = model.plannedMinutes(todo), !todo.done {
                            Chip(text: "~\(estimateText(p))", color: p == todo.estimateMinutes ? .gray : .purple, icon: "hourglass")
                                .help(p == todo.estimateMinutes ? EstimateHowItWorks.short : "Your guess, adjusted for how long things usually take you.")
                        }
                        EnergyChips(todo: todo)
                        if let p = model.project(todo.projectID) {
                            Chip(text: p.name, color: Color(hex: p.colorHex), icon: "folder.fill")
                        }
                        ForEach(todo.tagIDs, id: \.self) { id in
                            if let t = model.tag(id) { Chip(text: t.name, color: Color(hex: t.colorHex), icon: "tag.fill") }
                        }
                        if let mapLink = PilotMapBridge.shared.backLink(forTodoID: todo.id) {
                            Button {
                                PilotMapBridge.shared.openBackLink(mapLink)
                            } label: {
                                Chip(text: mapLink.mapTitle, color: .indigo, icon: "point.3.connected.trianglepath.dotted")
                            }
                            .buttonStyle(.plain)
                            .help("Open “\(mapLink.topicTitle)” in PilotMap")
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
                    .padding(.leading, compact ? 0 : 30)     // in the narrow panel, use the full width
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
                Button("Block Time on Calendar…") { model.askToBlock(todo) }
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

/// "Tue 2:00 PM", or "today 2:00 PM".
func blockText(_ d: Date) -> String {
    let cal = Calendar.current
    let time = d.formatted(date: .omitted, time: .shortened)
    if cal.isDateInToday(d) { return "today \(time)" }
    if cal.isDateInTomorrow(d) { return "tomorrow \(time)" }
    return "\(d.formatted(.dateTime.weekday(.abbreviated))) \(time)"
}

/// The Calendar row in a to-do: block time for it, or see when you did.
struct BlockRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem

    var body: some View {
        TodoFieldRow {
            Label("Calendar", systemImage: "calendar.badge.plus")
        } controls: {
            if let s = todo.blockStart, let e = todo.blockEnd, e > Date() {
                Text("Blocked \(blockText(s)) – \(e.formatted(date: .omitted, time: .shortened))").foregroundStyle(.teal)
                Button("Block again…") { model.askToBlock(todo) }.controlSize(.small)
            } else {
                Button("Block time…") { model.askToBlock(todo) }
                    .help("Put this on your calendar, in the first free slot that fits")
            }
        }
    }
}

/// The fields shown when you click a to-do open. Changes save as you make them.
struct TodoInlineEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.todoCompact) private var compact
    @Bindable var todo: TodoItem
    let openFullEditor: () -> Void

    @State private var showMore = false

    /// Any of the folded fields already filled in?
    private var hasExtras: Bool {
        !todo.repeatJSON.isEmpty || todo.estimateMinutes != nil || todo.energy != nil || todo.place != nil
            || !todo.locationText.isEmpty
            || todo.blockStart != nil || todo.projectID != nil || !todo.tagIDs.isEmpty
    }

    @ViewBuilder private var extraFields: some View {
        TodoRepeatRow(todo: todo)
        EstimateRow(todo: todo)
        EnergyRow(todo: todo)
        BlockRow(todo: todo)
        TodoTravelRow(todo: todo)        // (6.2) where it is, and how you'll get there
        TodoFieldRow {
            Text("Project").font(.caption).foregroundStyle(.secondary)
        } controls: {
            Picker("", selection: Binding(get: { todo.projectID }, set: { todo.projectID = $0; model.save() })) {
                Text("None").tag(String?.none)
                ForEach(model.projects.filter { !$0.archived }) { Text($0.name).tag(Optional($0.id)) }
            }
            .labelsHidden()
            .fixedSize()
        }
        TagToggles(selected: Binding(get: { todo.tagIDs }, set: { todo.tagIDs = $0; model.save() }))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Title", text: $todo.title, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .onSubmit { model.save() }

            TodoFieldRow {
                Text("Priority").font(.caption).foregroundStyle(.secondary)
            } controls: {
                // (4.8.3) Not a system segmented picker: inside a list row, that control updates the
                // accessibility info while SwiftUI is mid-update, which loops forever (the Block time / Save freeze).
                PilotSegments(selection: Binding(get: { todo.priority }, set: { todo.priority = $0; model.save() }),
                              options: Priority.allCases.map { ($0, $0.label) })
                .fixedSize()
            }

            OptionalDateRow(label: "Due", icon: "flag", value: Binding(
                get: { todo.dueDate },
                set: { todo.dueDate = $0; model.save(); model.scheduleTodo(todo) }))
            OptionalDateRow(label: "Remind me", icon: "bell", value: Binding(
                get: { todo.remindAt },
                set: { todo.remindAt = $0; model.save(); model.scheduleTodo(todo) }))

            // In the narrow panel beside an email, the less-used fields fold away under "More"
            // (it starts open when one of them is already set, so nothing you filled in is ever hidden).
            if compact {
                // A real button (blue, like a link), so it's obvious it can be clicked: the whole line opens it.
                Button { withPilotAnimation { showMore.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showMore ? "chevron.down.circle.fill" : "plus.circle.fill")
                        Text(showMore ? "Fewer fields" : "More fields").fontWeight(.semibold)
                        if !showMore {
                            Text("Repeat · Estimate · Energy · Calendar · Project · Tags")
                                .lineLimit(1)
                                .opacity(0.8)
                        }
                        Spacer(minLength: 0)
                    }
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .padding(.vertical, 5).padding(.horizontal, 8)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.10)))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(showMore ? "Hide the extra fields" : "Show Repeat, Estimate, Energy, Calendar, Project and Tags")
                if showMore {
                    VStack(alignment: .leading, spacing: 10) { extraFields }
                        .transition(.opacity)
                }
            } else {
                extraFields
            }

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
        .padding(compact ? 8 : 10)
        .onAppear { if hasExtras { showMore = true } }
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
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                }
            }
            .listStyle(.plain)

            if let m = meta {
                NotesBox(meta: m)
            }
        }
        .padding(10)
        .environment(\.todoCompact, true)      // narrow panel: rows wrap instead of being cut off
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
    let toolbarOverlap: CGFloat
    @AppStorage("todoGrouping") private var grouping: TodoGrouping = .due
    @AppStorage("todoSort") private var sort: TodoSort = .due
    @AppStorage("hideDoneTodos") private var hideDone = false
    @State private var filter = ""
    @State private var quick = ""
    @State private var editing: TodoDraft?
    @State private var page: TodoPage = .open
    @State private var justCleared: Int?
    @AppStorage("goodFitsFolded") private var fitsFolded = false

    enum TodoPage: Hashable { case open, completed, deleted }

    var body: some View {
        VStack(spacing: 0) {
            dashboardHeader
            switch page {
            case .open: openList
            case .completed: ArchiveView(fixedTab: .completed)
            case .deleted: ArchiveView(fixedTab: .deleted)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)   // every tab starts at the top, even when empty
        .sheet(item: $editing) { TodoEditor(draft: $0) }
        // "New to-do…" from the command bar.
        .onChange(of: model.newTodoRequest, initial: true) {
            guard model.newTodoRequest else { return }
            model.newTodoRequest = false
            var d = TodoDraft(title: ""); d.projectID = projectID; d.tagIDs = tagID.map { [$0] } ?? []
            editing = d
        }
    }

    private var dashboardHeader: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(title).font(.largeTitle.bold())
                    DayPhaseIcon().font(.title2)
                    if page == .open {
                        Text("\(filtered.filter { !$0.done }.count) open").foregroundStyle(.secondary)
                            .pilotRollingNumber(filtered.filter { !$0.done }.count)
                    }
                    Spacer()
                    if page == .open { stats }
                }
                // To-dos / Completed / Recently Deleted live together here.
                PilotSegments(selection: $page, options: [
                    (TodoPage.open, "To-dos"),
                    (TodoPage.completed, "Completed (\(completedCount))"),
                    (TodoPage.deleted, "Recently Deleted (\(deletedCount))")
                ])
                .fixedSize()

                if page == .open {
                    TodayPulseRail()
                    openControls
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 14)
            // toolbarOverlap = title bar (~28pt) + toolbar. Safe area covers title bar.
            .padding(.top, 4 + max(0, toolbarOverlap - 28))
            .daySkyBackground(strength: 0.45)     // a light wash of the time of day behind the heading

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
        }
    }

    private var completedCount: Int {
        model.todos.filter { $0.clearedAt != nil && $0.deletedAt == nil }.count
            + model.completedEvents.values.filter { $0.clearedAt != nil }.count
    }
    private var deletedCount: Int { model.todos.filter { $0.deletedAt != nil }.count }

    private var openControls: some View {
        HStack(spacing: 8) {
            TextField("Quick add: type a to-do and press Return", text: $quick)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    let t = quick.trimmingCharacters(in: .whitespaces)
                    if !t.isEmpty { model.addTodo(title: t, tagIDs: tagID.map { [$0] } ?? [], projectID: projectID) }
                    quick = ""
                }

            filterField

            Menu {
                Picker("Group by", selection: $grouping) {
                    ForEach(TodoGrouping.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Sort by", selection: $sort) {
                    ForEach(TodoSort.allCases) { Text($0.rawValue).tag($0) }
                }
                Divider()
                Toggle("Hide done", isOn: $hideDone)
                Divider()
                Button {
                    let n = model.completedToClear
                    model.clearCompleted()
                    justCleared = n
                } label: {
                    Label("Clear completed (\(model.completedToClear))", systemImage: "checkmark.circle.badge.xmark")
                }
                .disabled(model.completedToClear == 0)
            } label: {
                Label("\(grouping.rawValue)", systemImage: "line.3.horizontal.decrease.circle")
                    .font(.callout)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Group (\(grouping.rawValue)), Sort (\(sort.rawValue)), Hide done, or Clear completed")

            Button {
                let n = model.completedToClear
                model.clearCompleted()
                justCleared = n
            } label: {
                Label(
                    model.completedToClear > 0 ? "Clear done (\(model.completedToClear))" : "Clear done",
                    systemImage: "checkmark.circle.badge.xmark"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(model.completedToClear == 0)
            .help("Clear checked/completed items from view (⌥⌘K). They stay recoverable in the Completed tab.")

            Button { editing = { var d = TodoDraft(title: ""); d.projectID = projectID; d.tagIDs = tagID.map { [$0] } ?? []; return d }() } label: {
                Label("New to-do", systemImage: "plus")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .keyboardShortcut("n", modifiers: [.command, .shift])
        }
    }

    private var filterField: some View {
        TextField("Filter…", text: $filter)
            .textFieldStyle(.roundedBorder)
            .frame(minWidth: 110, maxWidth: 170)
            .help("Filter to-dos (supports AND, OR, NOT)")
    }

    @ViewBuilder private var openList: some View {
        // To-dos from earlier days sit calmly inside the list as the first section so tasks start above the fold.
        let late = filtered.filter(\.needsNewDate)
        let rest = filtered.filter { !$0.needsNewDate }
        let groups = grouped(rest)
        if rest.isEmpty && late.isEmpty {
            PilotEmpty(title: "No to-dos here", symbol: "checklist", message: "Type one in the box above and press Return, use “Add to-do from this email” on any email, or press ⌘K and just type it.",
                       tint: .purple, accent: "plus")
        } else {
            List {
                if !late.isEmpty {
                    Section {
                        NeedsNewDateCard(items: late)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                            .listRowSeparator(.hidden)
                    }
                }
                if rest.isEmpty {
                    PilotEmpty(title: "Nothing else planned", symbol: "checkmark.seal", message: "Give the ones above a new date when you're ready.", tint: .green)
                        .listRowSeparator(.hidden)
                } else {
                    // You said how you feel / where you are: the to-dos that suit that, first.
                    let fits = Array(rest.filter { !$0.done && EnergyNow.shared.goodFit($0) }.prefix(6))
                    if !fits.isEmpty {
                        Section {
                            if !fitsFolded {
                                ForEach(fits) { t in
                                    TodoRow(todo: t) { editing = TodoDraft(editing: t) }
                                        .listRowBackground(
                                            RoundedRectangle(cornerRadius: 8).fill(Color.mint.opacity(0.13))
                                                .padding(.horizontal, 4).padding(.vertical, 1)
                                        )
                                }
                            }
                        } header: {
                            GoodFitsHeader(count: fits.count, folded: $fitsFolded)
                        }
                    }
                    ForEach(groups, id: \.title) { g in
                        Section {
                            ForEach(g.items) { t in
                                TodoRow(todo: t) { editing = TodoDraft(editing: t) }
                                    .overlay(alignment: .topTrailing) {
                                        if fits.contains(where: { $0.id == t.id }) && !fitsFolded {
                                            Image(systemName: "bolt.heart.fill")
                                                .font(.caption2).foregroundStyle(.mint)
                                                .padding(.top, 4)
                                                .help("Also in “Good fits right now” above")
                                        }
                                    }
                            }
                        } header: {
                            HStack {
                                if let c = g.color { Circle().fill(c).frame(width: 8, height: 8) }
                                Text(g.title)
                                Text("\(g.items.count)").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
            .themedBackground()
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
        if EnergyNow.shared.onlyFits && EnergyNow.shared.isSet { list = list.filter { $0.done || EnergyNow.shared.fits($0) } }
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

extension TodoLayout {
    /// The narrower label column used in the side panel next to an email.
    static let compactLabelWidth: CGFloat = 100
}

/// True in narrow places (the to-do panel beside an email): less indenting, a narrower label column.
private struct TodoCompactKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    var todoCompact: Bool {
        get { self[TodoCompactKey.self] }
        set { self[TodoCompactKey.self] = newValue }
    }
}

/// One labelled row in a to-do (Due, Repeat, Estimate…). Label and controls sit side by side when
/// there's room; when there isn't, the controls move under the label and wrap, instead of being cut off.
struct TodoFieldRow<Title: View, Controls: View>: View {
    @Environment(\.todoCompact) private var compact
    var indent: CGFloat = 20        // lines labels up after the Due / Remind me checkboxes
    @ViewBuilder let title: Title
    @ViewBuilder let controls: Controls

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                title
                    .padding(.leading, indent)
                    .frame(width: compact ? TodoLayout.compactLabelWidth : TodoLayout.labelWidth, alignment: .leading)
                controls
                Spacer(minLength: 0)
            }
            VStack(alignment: .leading, spacing: 4) {
                title.padding(.leading, indent)
                WrapLayout(spacing: 6) { controls }
                    .padding(.leading, 20)
            }
        }
    }
}

/// Single horizontal Liquid Glass pill rail inside the To-do Dashboard's DaySky header.
/// Replaces the 5 stacked full-width strips (Energy, Done Today, Routines, Stalled, Day Fit)
/// while keeping every capability one click away in a clean popover.
struct TodayPulseRail: View {
    @Environment(AppModel.self) private var model
    @State private var energy = EnergyNow.shared
    @State private var focus = PilotFocus.shared
    @State private var routines = RoutineStore.shared

    @State private var showEnergy = false
    @State private var showDone = false
    @State private var showRoutines = false
    @State private var showStalled = false
    @State private var showDayFit = false

    private var energyText: String {
        let parts = [energy.level?.needs, energy.place?.label].compactMap { $0 }
        return parts.isEmpty ? "Energy" : parts.joined(separator: " · ")
    }

    var body: some View {
        let doneCount = model.doneToday.count
        let todayRoutines = routines.occurrences(on: Date(), model: model)
        let stalled = model.stalledProjects
        let fit = model.dayFit()

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                // 1. Energy & Place
                Button { showEnergy.toggle() } label: {
                    PilotPulsePill(
                        icon: "bolt.heart.fill",
                        text: energyText,
                        tint: .mint,
                        active: energy.isSet
                    )
                }
                .buttonStyle(.plain)
                .help("Set your current energy and location to surface to-dos that fit right now")
                .popover(isPresented: $showEnergy, arrowEdge: .bottom) {
                    EnergyBar(showOnlyFits: true)
                        .padding(14)
                        .frame(minWidth: 460)
                }

                // 2. Done Today (+ focus time)
                Button { showDone.toggle() } label: {
                    let focusStr = focus.focusedToday >= 60 ? " · \(duration(focus.focusedToday))" : ""
                    PilotPulsePill(
                        icon: "checkmark.seal.fill",
                        text: doneCount == 0 ? "0 done today" : "\(doneCount) done\(focusStr)",
                        tint: .green,
                        active: doneCount > 0
                    )
                }
                .buttonStyle(.plain)
                .help("See everything you finished today and your focus stretches")
                .popover(isPresented: $showDone, arrowEdge: .bottom) {
                    DoneTodayList()
                        .padding(14)
                        .frame(width: 360)
                }

                // 3. Routines (shown when there are routines today or auto-moved events)
                if !todayRoutines.isEmpty || !routines.lastAutoMoved.isEmpty {
                    let doneRoutines = todayRoutines.filter { routines.isDone($0.routine, on: $0.day) }.count
                    Button { showRoutines.toggle() } label: {
                        PilotPulsePill(
                            icon: "repeat.circle.fill",
                            text: todayRoutines.isEmpty ? "Routines" : "Routines \(doneRoutines)/\(todayRoutines.count)",
                            tint: .purple,
                            active: doneRoutines < todayRoutines.count
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Today's routines and time blocks")
                    .popover(isPresented: $showRoutines, arrowEdge: .bottom) {
                        TodayRoutinesStrip(showManage: true)
                            .frame(width: 440)
                    }
                }

                // 4. Stalled Projects (shown only when a project has stalled)
                if !stalled.isEmpty {
                    Button { showStalled.toggle() } label: {
                        PilotPulsePill(
                            icon: "exclamationmark.circle",
                            text: "\(stalled.count) stalled",
                            tint: .brown,
                            active: true
                        )
                    }
                    .buttonStyle(.plain)
                    .help("Projects with open to-dos that haven't moved recently")
                    .popover(isPresented: $showStalled, arrowEdge: .bottom) {
                        StalledProjectsCard()
                            .frame(width: 440)
                    }
                }

                // 5. Day Fit (shown when today has planned or unestimated to-dos)
                if let fit, fit.planned > 0 || fit.unestimated > 0 {
                    let fits = fit.over <= 0
                    let label: String = fit.planned > 0
                        ? (fits ? "~\(estimateText(fit.planned)) · fits" : "~\(estimateText(fit.over)) over")
                        : "\(fit.unestimated) unestimated"
                    Button { showDayFit.toggle() } label: {
                        PilotPulsePill(
                            icon: fits ? "checkmark.circle" : "scalemass",
                            text: label,
                            tint: fits ? .green : .orange,
                            active: !fits
                        )
                    }
                    .buttonStyle(.plain)
                    .help("How today's planned to-dos fit into your free time")
                    .popover(isPresented: $showDayFit, arrowEdge: .bottom) {
                        DayFitBanner()
                            .frame(width: 420)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }
}

/// The heading of "Good fits right now": says what it's based on, so it's clear these are picks
/// from the list below (not duplicates), and folds away if you'd rather not see them.
struct GoodFitsHeader: View {
    let count: Int
    @Binding var folded: Bool
    @State private var now = EnergyNow.shared

    private var basis: String {
        [now.level?.needs, now.place?.label].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "bolt.heart.fill")
                .foregroundStyle(.white)
                .font(.caption)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.mint.gradient))
            VStack(alignment: .leading, spacing: 1) {
                Text("Good fits right now").font(.subheadline.bold()).foregroundStyle(.primary)
                Text(basis.isEmpty ? "Picked from your list below" : "Picked from your list below for: \(basis)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(folded ? "Show \(count)" : "Hide") { withPilotAnimation { folded.toggle() } }
                .buttonStyle(.borderless).font(.caption)
        }
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.mint.opacity(0.10)))
        .overlay(alignment: .leading) {
            RoundedRectangle(cornerRadius: 2).fill(Color.mint).frame(width: 3).padding(.vertical, 4)
        }
        .textCase(nil)
    }
}

// MARK: - Actual toolbar overlap in the hosting window

/// A zero-sized AppKit view that reports how much of the content view sits
/// underneath the window's title bar/toolbar. A standard window returns zero;
/// a full-size content view returns the real toolbar height.
struct ToolbarOverlapReader: NSViewRepresentable {
    let report: (CGFloat) -> Void

    func makeNSView(context: Context) -> ToolbarOverlapView {
        let view = ToolbarOverlapView()
        view.report = report
        view.scheduleMeasurement()
        return view
    }

    func updateNSView(_ view: ToolbarOverlapView, context: Context) {
        view.report = report
        view.scheduleMeasurement()
    }
}

final class ToolbarOverlapView: NSView {
    var report: ((CGFloat) -> Void)?
    private var measurementScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        scheduleMeasurement()
    }

    override func layout() {
        super.layout()
        scheduleMeasurement()
    }

    func scheduleMeasurement() {
        guard !measurementScheduled else { return }
        measurementScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.measurementScheduled = false
            guard let window = self.window, let contentView = window.contentView else {
                self.report?(0)
                return
            }
            let overlap = max(0, contentView.frame.height - window.contentLayoutRect.height)
            self.report?(overlap.rounded())
        }
    }
}
