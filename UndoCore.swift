import Foundation

// MARK: - Shared Undo History (9.3 / iPhone 5.2)
//
// Keeps the last 30 reversible actions in memory (archive, complete, delete, move, set aside, remind,
// snooze, to-do edits/deletes, calendar edits/deletes, note conversions) with a 6-second toast.
// Shared by both macOS and iOS targets.

@MainActor @Observable
final class UndoHistory {
    static let shared = UndoHistory()

    struct Entry: Identifiable {
        let id = UUID()
        let label: String
        let date: Date
        let undo: @MainActor () async -> Bool
    }

    static let maxEntries = 30
    static let toastDuration: Duration = .seconds(6)

    private(set) var entries: [Entry] = []
    var toast: Entry?
    var lastError: String?
    private(set) var isUndoing = false

    /// Platform hook (Mac registers with NSUndoManager so Edit → Undo / ⌘Z works natively).
    var onRecord: ((Entry) -> Void)?
    /// Platform hook for logging failures (Mac logs to ProblemLog).
    var onError: ((String) -> Void)?

    private var toastTask: Task<Void, Never>?

    private init() {}

    func record(_ label: String, undo: @escaping @MainActor () async -> Bool) {
        let entry = Entry(label: label, date: Date(), undo: undo)
        entries.insert(entry, at: 0)
        if entries.count > Self.maxEntries {
            entries.removeLast(entries.count - Self.maxEntries)
        }
        showToast(entry)
        onRecord?(entry)
    }

    private func showToast(_ entry: Entry) {
        toastTask?.cancel()
        toast = entry
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: Self.toastDuration, tolerance: .seconds(0.3))
            guard !Task.isCancelled else { return }
            if self?.toast?.id == entry.id {
                self?.toast = nil
            }
        }
    }

    func dismissToast() {
        toastTask?.cancel()
        toastTask = nil
        toast = nil
    }

    @discardableResult
    func undo(_ entry: Entry? = nil) async -> Bool {
        guard !isUndoing else { return false }
        guard let target = entry ?? entries.first else { return false }
        guard let idx = entries.firstIndex(where: { $0.id == target.id }) else { return false }

        entries.remove(at: idx)
        if toast?.id == target.id { dismissToast() }

        isUndoing = true
        let ok = await target.undo()
        isUndoing = false

        if !ok {
            let msg = "Couldn't undo “\(target.label)”."
            lastError = msg
            onError?(msg)
        }
        return ok
    }

    func clear() {
        entries.removeAll()
        dismissToast()
    }
}
