import SwiftUI

/// Where finished and deleted things go, so you can look back or bring them back.
/// Shown inside the To-dos page (Completed / Recently Deleted tabs).
struct ArchiveView: View {
    @Environment(AppModel.self) private var model
    enum Tab: String, CaseIterable, Identifiable { case completed = "Completed", deleted = "Recently Deleted"; var id: String { rawValue } }
    let fixedTab: Tab
    @State private var filter = ""
    @State private var confirmEmpty = false

    private var tab: Tab { fixedTab }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(tab == .completed
                     ? "Finished items you cleared. Put them back on your lists any time."
                     : "Deleted to-dos wait here, so a slip of the finger is never permanent.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(width: 200)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            Divider()

            switch tab {
            case .completed: completedList
            case .deleted: deletedList
            }
        }
        .confirmationDialog("Delete these to-dos for good?", isPresented: $confirmEmpty) {
            Button("Delete for good", role: .destructive) { model.emptyRecentlyDeleted() }
        } message: { Text("This can't be undone.") }
    }

    private func matches(_ text: String) -> Bool {
        guard let expr = SearchExpr.parse(filter) else { return true }
        return expr.matches(text)
    }

    // MARK: Completed

    private var clearedTodos: [TodoItem] {
        model.todos.filter { $0.clearedAt != nil && $0.deletedAt == nil && matches("\($0.title) \($0.notes) \($0.conversationTitle)") }
            .sorted { ($0.doneAt ?? $0.clearedAt ?? .distantPast) > ($1.doneAt ?? $1.clearedAt ?? .distantPast) }
    }

    private var clearedEvents: [CompletedEvent] {
        model.completedEvents.values.filter { $0.clearedAt != nil && matches("\($0.title) \($0.calendarName)") }
            .sorted { $0.completedAt > $1.completedAt }
    }

    @ViewBuilder private var completedList: some View {
        if clearedTodos.isEmpty && clearedEvents.isEmpty {
            ContentUnavailableView("Nothing here yet", systemImage: "checkmark.seal",
                                   description: Text("When you click “Clear completed”, finished to-dos and ticked-off events move here."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                if !clearedTodos.isEmpty {
                    Section("To-dos") {
                        ForEach(clearedTodos) { t in
                            HStack {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.title).strikethrough()
                                    Text(detail(t)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Put back") { model.restore(t) }.controlSize(.small)
                                    .help("Show it in your lists again (still marked done)")
                                Button("Not done") { model.restore(t); model.toggleDone(t) }.controlSize(.small)
                                    .help("Bring it back as an open to-do")
                            }
                            .contextMenu {
                                Button("Delete", role: .destructive) { model.deleteTodo(t) }
                            }
                        }
                    }
                }
                if !clearedEvents.isEmpty {
                    Section("Calendar events you ticked off") {
                        ForEach(clearedEvents) { e in
                            HStack {
                                Image(systemName: "checkmark.square.fill").foregroundStyle(.green)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(e.title).strikethrough()
                                    Text("\(e.start.formatted(date: .abbreviated, time: .shortened)) · \(e.calendarName) · ticked \(e.completedAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Put back") { model.restoreEvent(e.key, untick: false) }.controlSize(.small)
                                Button("Not done") { model.restoreEvent(e.key, untick: true) }.controlSize(.small)
                            }
                        }
                    }
                }
            }
            .listStyle(.inset)
            .themedBackground()
        }
    }

    private func detail(_ t: TodoItem) -> String {
        var parts: [String] = []
        if let d = t.doneAt { parts.append("Done \(d.formatted(date: .abbreviated, time: .shortened))") }
        if let p = model.project(t.projectID) { parts.append(p.name) }
        if !t.conversationTitle.isEmpty { parts.append(t.conversationTitle) }
        return parts.joined(separator: " · ")
    }

    // MARK: Recently deleted

    private var deleted: [TodoItem] {
        model.todos.filter { $0.deletedAt != nil && matches("\($0.title) \($0.notes) \($0.conversationTitle)") }
            .sorted { ($0.deletedAt ?? .distantPast) > ($1.deletedAt ?? .distantPast) }
    }

    @ViewBuilder private var deletedList: some View {
        if deleted.isEmpty {
            ContentUnavailableView("Nothing deleted", systemImage: "trash",
                                   description: Text("Deleted to-dos wait here so a slip of the finger is never permanent."))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                List {
                    ForEach(deleted) { t in
                        HStack {
                            Image(systemName: "trash").foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(t.title)
                                Text("Deleted \(t.deletedAt?.formatted(date: .abbreviated, time: .shortened) ?? "")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Restore") { model.restore(t) }.buttonStyle(.borderedProminent).controlSize(.small)
                            Button("Delete for good", role: .destructive) { model.deleteForever(t) }.controlSize(.small)
                        }
                    }
                }
                .listStyle(.inset)
                .themedBackground()
                HStack {
                    Text("Only to-dos are kept here. Deleted emails go to Gmail's Trash (Folders → Trash) for 30 days.")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Empty Recently Deleted…", role: .destructive) { confirmEmpty = true }
                }
                .padding(10)
            }
        }
    }
}
