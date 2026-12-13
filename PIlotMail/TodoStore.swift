import Foundation
import SwiftData

/// Dedicated observable service managing local To-dos, Tags, Projects, and time-block requests.
@MainActor
@Observable
final class TodoStore {
    var todos: [TodoItem] = []
    /// "Block time on your calendar" waiting to be shown by the main window.
    var blockRequest: BlockRequest?
    var tags: [PilotTag] = []
    var projects: [Project] = []

    /// To-dos still on your lists (done ones included, crossed out, until you clear them).
    var liveTodos: [TodoItem] { todos.filter(\.isLive) }

    func load(from context: ModelContext) {
        todos = (try? context.fetch(FetchDescriptor<TodoItem>())) ?? []
        tags = ((try? context.fetch(FetchDescriptor<PilotTag>())) ?? []).sorted { $0.name.lowercased() < $1.name.lowercased() }
        projects = ((try? context.fetch(FetchDescriptor<Project>())) ?? []).sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    func openTodos(for conversationKey: String, memberKeys: [String]) -> [TodoItem] {
        let keys = Set(memberKeys + [conversationKey])
        return liveTodos.filter { !$0.done && keys.contains($0.conversationKey ?? "") }
    }

    func allTodos(for conversationKey: String, memberKeys: [String]) -> [TodoItem] {
        let keys = Set(memberKeys + [conversationKey])
        return liveTodos.filter { keys.contains($0.conversationKey ?? "") }
            .sorted { ($0.done ? 1 : 0, $0.createdAt) < ($1.done ? 1 : 0, $0.createdAt) }
    }

    func scheduleTodo(_ t: TodoItem) {
        if let r = t.remindAt, !t.done {
            Notifier.schedule(id: "todo-remind|\(t.id)", title: "To-do reminder", body: t.title, at: r, level: .urgent, group: .todos)
        } else { Notifier.cancel(id: "todo-remind|\(t.id)") }
        if let d = t.dueDate, !t.done {
            Notifier.schedule(id: "todo-due|\(t.id)", title: "Due now", body: t.title, at: d, level: .urgent, group: .todos)
        } else { Notifier.cancel(id: "todo-due|\(t.id)") }
    }

    @discardableResult
    func addTodo(title: String, notes: String = "", priority: Priority = .normal, due: Date? = nil, remind: Date? = nil,
                 tagIDs: [String] = [], projectID: String? = nil,
                 conversation: Conversation? = nil, message: MailMessage? = nil,
                 conversationProjectID: String? = nil,
                 context: ModelContext?, save: () -> Void, onEmailNotes: (TodoItem) -> Void) -> TodoItem {
        let t = TodoItem(title: title)
        t.notes = notes
        t.priority = priority
        t.dueDate = due
        t.remindAt = remind
        t.tagIDs = tagIDs
        if let conversation {
            t.conversationKey = message.map { "\($0.account)|\($0.threadID)" } ?? conversation.latest.id
            t.conversationTitle = conversation.title
            t.account = message?.account ?? conversation.latest.account
            t.projectID = projectID ?? conversationProjectID
        } else {
            t.projectID = projectID
        }
        t.messageID = message?.id
        context?.insert(t)
        todos.append(t)
        save()
        scheduleTodo(t)
        if t.conversationKey != nil, UserDefaults.standard.object(forKey: "autoEmailNotes") as? Bool ?? true {
            onEmailNotes(t)
        }
        return t
    }

    func toggleDone(_ t: TodoItem, recordUndo: Bool = true, onRepeat: (TodoItem) -> Void, save: @escaping @MainActor () -> Void) {
        let snap = recordUndo ? TodoDTO(t) : nil
        t.done.toggle()
        t.doneAt = t.done ? Date() : nil
        if t.done { onRepeat(t) }
        save()
        scheduleTodo(t)
        if let snap {
            let label = t.done ? "Completed “\(t.title)”" : "Reopened “\(t.title)”"
            UndoHistory.shared.record(label) { [weak self] in
                snap.apply(to: t)
                save()
                self?.scheduleTodo(t)
                return true
            }
        }
    }

    func deleteTodo(_ t: TodoItem, recordUndo: Bool = true, save: @escaping @MainActor () -> Void) {
        let snap = recordUndo ? TodoDTO(t) : nil
        Notifier.cancel(id: "todo-remind|\(t.id)")
        Notifier.cancel(id: "todo-due|\(t.id)")
        t.deletedAt = Date()
        save()
        if let snap {
            UndoHistory.shared.record("Deleted “\(t.title)”") { [weak self] in
                snap.apply(to: t)
                save()
                self?.scheduleTodo(t)
                return true
            }
        }
    }

    func restore(_ t: TodoItem, save: () -> Void) {
        t.deletedAt = nil
        t.clearedAt = nil
        save()
        scheduleTodo(t)
    }

    func deleteForever(_ t: TodoItem, context: ModelContext?, save: () -> Void) {
        todos.removeAll { $0.id == t.id }
        context?.delete(t)
        save()
    }

    func emptyRecentlyDeleted(context: ModelContext?, save: () -> Void) {
        for t in todos where t.deletedAt != nil { context?.delete(t) }
        todos.removeAll { $0.deletedAt != nil }
        save()
    }

    var completedUnclearCount: Int {
        todos.filter { $0.isLive && $0.done }.count
    }

    func clearCompleted(at now: Date, save: () -> Void) {
        for t in todos where t.isLive && t.done { t.clearedAt = now }
        save()
    }

    // MARK: - Tags & Projects

    @discardableResult
    func createTag(_ name: String, colorHex: String, context: ModelContext?, save: () -> Void) -> PilotTag {
        if let existing = tags.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return existing }
        let t = PilotTag(name: name, colorHex: colorHex)
        context?.insert(t)
        tags.append(t)
        tags.sort { $0.name.lowercased() < $1.name.lowercased() }
        save()
        return t
    }

    func deleteTag(_ tag: PilotTag, metas: [String: ConversationMeta], context: ModelContext?, save: () -> Void) {
        for m in metas.values { m.tagIDs.removeAll { $0 == tag.id } }
        for t in todos { t.tagIDs.removeAll { $0 == tag.id } }
        tags.removeAll { $0.id == tag.id }
        context?.delete(tag)
        save()
    }

    @discardableResult
    func createProject(_ name: String, colorHex: String, context: ModelContext?, save: () -> Void) -> Project {
        let p = Project(name: name, colorHex: colorHex)
        context?.insert(p)
        projects.append(p)
        projects.sort { $0.name.lowercased() < $1.name.lowercased() }
        save()
        return p
    }

    func deleteProject(_ p: Project, metas: [String: ConversationMeta], context: ModelContext?, save: () -> Void) {
        for m in metas.values where m.projectID == p.id { m.projectID = nil }
        for t in todos where t.projectID == p.id { t.projectID = nil }
        projects.removeAll { $0.id == p.id }
        context?.delete(p)
        save()
    }

    func tag(_ id: String) -> PilotTag? { tags.first { $0.id == id } }
    func project(_ id: String?) -> Project? { id.flatMap { pid in projects.first { $0.id == pid } } }
}
