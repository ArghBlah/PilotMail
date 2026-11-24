import SwiftUI

/// One small step of a to-do ("Break it down").
struct TodoStep: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var text: String
    var done = false
}

extension TodoItem {
    /// The steps, stored as JSON so adding them didn't need a database change beyond one text field.
    var steps: [TodoStep] {
        get {
            guard !stepsJSON.isEmpty, let d = stepsJSON.data(using: .utf8),
                  let s = try? JSONDecoder().decode([TodoStep].self, from: d) else { return [] }
            return s
        }
        set {
            stepsJSON = newValue.isEmpty ? "" : (try? String(data: JSONEncoder().encode(newValue), encoding: .utf8)) ?? ""
        }
    }

    var nextStep: TodoStep? { steps.first { !$0.done } }

    /// Due before today and not done: shown calmly under "Needs a new date" instead of shouting "overdue".
    var needsNewDate: Bool {
        guard !done, isLive, let d = dueDate else { return false }
        return d < Calendar.current.startOfDay(for: Date())
    }
}

/// Keeps track of which to-dos are being broken down right now (so buttons can show a spinner).
@MainActor @Observable
final class StepHelper {
    static let shared = StepHelper()
    var working: Set<String> = []
    var message: [String: String] = [:]

    /// Asks the on-device model for steps and adds them after any you already have.
    func breakDown(_ t: TodoItem, model: AppModel) async {
        guard !working.contains(t.id) else { return }
        working.insert(t.id)
        defer { working.remove(t.id) }
        message[t.id] = nil
        // From an email? Make sure the notes have its summary and details first, so the steps are specific.
        if t.conversationKey != nil && !EmailNotes.shared.hasEmailNotes(t) {
            await EmailNotes.shared.fill(t, model: model)
        }
        var context = ""
        if let key = t.conversationKey, let msgs = model.messageCache[key] ?? MessageCache.load(key) {
            let m = msgs.first { $0.id == t.messageID } ?? msgs.last
            context = m.map { EmailNotes.withoutQuotedReplies(MIME.plainText($0.html)) } ?? ""
        }
        guard let lines = await TaskWriter.breakDown(title: t.title, notes: t.notes, context: context) else {
            message[t.id] = TaskWriter.isAvailable
                ? "Couldn't come up with steps this time. Try again, or add a few details to the notes first."
                : "Apple Intelligence isn't available on this Mac, so add steps yourself below."
            return
        }
        let existing = Set(t.steps.map { $0.text.lowercased() })
        t.steps += lines.filter { !existing.contains($0.lowercased()) }.map { TodoStep(text: $0) }
        model.save()
    }
}

/// The step list: tick steps off, edit, reorder, add your own, or have them written for you.
struct StepsEditor: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem
    var big = false                  // focus mode shows them larger
    @State private var newStep = ""
    @State private var helper = StepHelper.shared

    var body: some View {
        let steps = todo.steps
        VStack(alignment: .leading, spacing: big ? 8 : 5) {
            HStack {
                Text("Steps").font(big ? .headline : .caption).foregroundStyle(.secondary)
                if !steps.isEmpty {
                    Text("\(steps.filter(\.done).count) of \(steps.count)").font(.caption).foregroundStyle(.secondary)
                }
                if helper.working.contains(todo.id) {
                    ProgressView().controlSize(.small)
                    Text("Breaking it down…").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button { Task { await helper.breakDown(todo, model: model) } } label: {
                        Label(steps.isEmpty ? "Break it down" : "Suggest more steps", systemImage: "sparkles")
                    }
                    .controlSize(.small)
                    .help("Apple Intelligence writes small first steps on your Mac. Nothing is sent anywhere.")
                    .disabled(!TaskWriter.isAvailable)
                }
                Spacer(minLength: 0)
            }
            if let msg = helper.message[todo.id] {
                Text(msg).font(.caption).foregroundStyle(.orange)
            } else if !TaskWriter.isAvailable && steps.isEmpty {
                Text("Apple Intelligence is off or not supported, so add steps yourself below.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ForEach(steps) { s in
                StepRow(todo: todo, step: s, big: big, isNext: s.id == todo.nextStep?.id)
            }

            HStack(spacing: 6) {
                Image(systemName: "plus").foregroundStyle(.secondary).font(.caption)
                TextField("Add a step…", text: $newStep)
                    .textFieldStyle(.plain)
                    .font(big ? .body : .callout)
                    .onSubmit {
                        let t = newStep.trimmingCharacters(in: .whitespaces)
                        guard !t.isEmpty else { return }
                        todo.steps.append(TodoStep(text: t))
                        model.save()
                        newStep = ""
                    }
            }

            if !steps.isEmpty && steps.allSatisfy(\.done) && !todo.done {
                HStack {
                    Image(systemName: "party.popper.fill").foregroundStyle(.green)
                    Text("Every step done!")
                    Button("Mark the to-do done") { model.toggleDone(todo) }.controlSize(.small)
                }
                .font(.callout)
            }
        }
    }
}

/// One step. It shows as plain text (so it can never look blank); double-click it, or use the ··· menu, to edit.
private struct StepRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem
    let step: TodoStep
    let big: Bool
    let isNext: Bool
    @State private var editing = false
    @State private var text = ""
    @FocusState private var focused: Bool

    private var font: Font { big && isNext ? .title3.weight(.semibold) : (big ? .body : .callout) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button { update { $0.done.toggle() } } label: {
                Image(systemName: step.done ? "checkmark.square.fill" : "square")
                    .foregroundStyle(step.done ? .green : (isNext ? .accentColor : .secondary))
            }
            .buttonStyle(.plain)
            if editing {
                TextField("Step", text: $text, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .font(font)
                    .focused($focused)
                    .onSubmit { commit() }
                    .onExitCommand { editing = false }      // Esc cancels
                    .onChange(of: focused) { if !focused { commit() } }
            } else {
                Text(step.text)
                    .font(font)
                    .strikethrough(step.done)
                    .foregroundStyle(step.done ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)   // hugs the text, so the buttons sit right beside it
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) { startEditing() }
                    .help("Double-click to edit")
            }
            if isNext && !step.done && !editing {
                Text("next").font(.caption2.bold()).foregroundStyle(Color.accentColor)
            }
            Menu {
                Button("Edit") { startEditing() }
                Button("Move up") { move(-1) }
                Button("Move down") { move(1) }
                Divider()
                Button("Delete step", role: .destructive) {
                    todo.steps.removeAll { $0.id == step.id }
                    model.save()
                }
            } label: { Image(systemName: "ellipsis") }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .opacity(0.6)
            Spacer(minLength: 0)
        }
    }

    private func startEditing() {
        text = step.text
        editing = true
        DispatchQueue.main.async { focused = true }
    }

    /// Saves the edit. Clearing the text deletes the step.
    private func commit() {
        guard editing else { return }
        editing = false
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty {
            todo.steps.removeAll { $0.id == step.id }
            model.save()
        } else if t != step.text {
            update { $0.text = t }
        }
    }

    private func update(_ change: (inout TodoStep) -> Void) {
        var all = todo.steps
        guard let i = all.firstIndex(where: { $0.id == step.id }) else { return }
        change(&all[i])
        todo.steps = all
        model.save()
    }

    private func move(_ by: Int) {
        var all = todo.steps
        guard let i = all.firstIndex(where: { $0.id == step.id }) else { return }
        let j = i + by
        guard j >= 0 && j < all.count else { return }
        all.swapAt(i, j)
        todo.steps = all
        model.save()
    }
}

/// "2 of 5 steps · next: Open the draft" under a to-do in lists.
struct StepsSummary: View {
    let todo: TodoItem
    var body: some View {
        let steps = todo.steps
        if !steps.isEmpty && !todo.done {
            HStack(spacing: 4) {
                Image(systemName: "list.bullet.indent")
                Text("\(steps.filter(\.done).count) of \(steps.count) steps")
                if let n = todo.nextStep { Text("· next: \(n.text)").lineLimit(1) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}
