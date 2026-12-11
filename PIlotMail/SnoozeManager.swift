import Foundation
import SwiftUI

/// Manages snoozed conversations (both Mac and iOS use shared types from OutgoingCore).
/// Conversations are hidden from the inbox until their unsnooze time, then they return.
@MainActor
@Observable
final class SnoozeManager {
    static let shared = SnoozeManager()

    /// Snoozed conversations, sorted by unsnooze time (soonest first).
    var snoozed: [SnoozedMail] = []

    /// The conversation just snoozed, for the "Snoozed until… Undo" bar.
    var justSnoozed: SnoozedMail?

    weak var model: AppModel?
    private var loopStarted = false

    /// IDs of conversations currently snoozed, used to keep them out of the Inbox across refreshes.
    var snoozedIDs: Set<String> { Set(snoozed.map(\.id)) }

    func isSnoozed(_ threadID: String, groupKey: String? = nil) -> Bool {
        let ids = snoozedIDs
        if ids.contains(threadID) { return true }
        if let g = groupKey, ids.contains(g) { return true }
        return false
    }

    private static func safeName(_ id: String) -> String {
        id.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
    }

    private static func fileURL(for id: String) -> URL {
        folder.appendingPathComponent(safeName(id) + ".json")
    }

    private var undoHideTask: Task<Void, Never>?
    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Snoozed", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Loads snoozed conversations from disk and starts the background loop.
    func start(model: AppModel) {
        self.model = model
        guard !loopStarted else { return }
        loopStarted = true

        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        snoozed = files.compactMap { try? JSONDecoder().decode(SnoozedMail.self, from: Data(contentsOf: $0)) }
            .sorted { $0.unsnoozeAt < $1.unsnoozeAt }

        // Process any overdue snoozes right away (e.g., Mac was off).
        Task { await processDue() }

        // Background loop: wakes when the next snooze is due (or every minute if none).
        Task {
            while true {
                await processDue()
                let next = snoozed.map(\.unsnoozeAt).min()
                let wait = next.map { min(max($0.timeIntervalSinceNow, 0.5), 60) } ?? 60
                let nap = Task { _ = try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(next == nil ? 10 : 0.5)) }
                napping = nap
                await nap.value
            }
        }
    }

    /// Snoozes a conversation: removes it from the inbox and stores it until `until`.
    func snooze(_ thread: MailThread, until: Date, showUndo: Bool = true) {
        guard let model else { return }

        let id = model.groupKey(for: thread.id) ?? thread.id
        let item = SnoozedMail(
            id: id,
            account: thread.account,
            threadID: thread.id.contains("|") ? String(thread.id.split(separator: "|").last ?? "") : thread.id,
            subject: thread.subject,
            from: thread.from,
            fromAddress: thread.fromAddress,
            snippet: thread.snippet,
            unsnoozeAt: until,
            messageCount: thread.messageCount,
            date: thread.date
        )

        // Remove from inbox/reminders/aside immediately
        model.inboxThreads.removeAll { model.groupKey(for: $0.id) == id }
        model.reminderThreads.removeAll { model.groupKey(for: $0.id) == id }
        model.setAsideThreads.removeAll { model.groupKey(for: $0.id) == id }

        // Add to snoozed and persist
        snoozed.removeAll { $0.id == id }
        snoozed.append(item)
        snoozed.sort { $0.unsnoozeAt < $1.unsnoozeAt }
        persist(item)
        SyncEngine.shared.syncSoon(5)

        if showUndo {
            justSnoozed = item
            undoHideTask?.cancel()
            undoHideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6), tolerance: .seconds(0.5))
                if self?.justSnoozed?.id == item.id { self?.justSnoozed = nil }
            }
            UndoHistory.shared.record("Snoozed “\(item.subject)”") { [weak self] in
                self?.unsnoozeNow(item.id)
                return true
            }
        }
        napping?.cancel()      // wake the loop so it knows when this one is due
    }

    /// Snoozes a conversation (from a Conversation object).
    func snooze(_ conversation: Conversation, until: Date, showUndo: Bool = true) {
        guard let model else { return }
        // Find a representative thread from the conversation (preferably from inbox)
        let thread = model.inboxThreads.first { model.groupKey(for: $0.id) == conversation.id }
            ?? model.reminderThreads.first { model.groupKey(for: $0.id) == conversation.id }
            ?? model.setAsideThreads.first { model.groupKey(for: $0.id) == conversation.id }
            ?? conversation.threads.first
        guard let thread else { return }
        snooze(thread, until: until, showUndo: showUndo)
    }

    /// Takes a conversation out of snooze (for Undo). Returns it so it can be restored to the inbox.
    @discardableResult
    func unsnooze(_ id: String) -> SnoozedMail? {
        guard let i = snoozed.firstIndex(where: { $0.id == id }) else { return nil }
        let item = snoozed.remove(at: i)
        try? FileManager.default.removeItem(at: Self.fileURL(for: id))
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(id).json"))
        if justSnoozed?.id == id { justSnoozed = nil }
        SyncEngine.shared.syncSoon(5)
        return item
    }

    /// Brings a snoozed conversation back to the inbox immediately.
    func unsnoozeNow(_ id: String) {
        guard unsnooze(id) != nil, let model else { return }
        // Add back to inbox - the model will fetch it on next refresh or we can add a placeholder
        // For now, just trigger a refresh so it reappears
        Task { await model.refresh() }
    }

    /// Processes all snoozed conversations that are due.
    private func processDue() async {
        guard let model else { return }
        guard !processingRound else { return }
        processingRound = true
        defer { processingRound = false }

        let now = Date()
        let due = snoozed.filter { $0.unsnoozeAt <= now }

        for item in due {
            // Remove from snoozed
            snoozed.removeAll { $0.id == item.id }
            try? FileManager.default.removeItem(at: Self.fileURL(for: item.id))
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(item.id).json"))
            if justSnoozed?.id == item.id { justSnoozed = nil }

            // Trigger a refresh so the conversation reappears in the inbox
            // The server still has it in the inbox (we only hid it locally)
            SyncEngine.shared.syncSoon(5)
            await model.refresh()
        }
    }

    /// Applies snooze changes arriving from SyncEngine (other Macs or iPhone).
    func applyFromSync(_ changes: [String: SyncRecord]) -> Set<String> {
        guard !changes.isEmpty else { return [] }
        var applied: Set<String> = []
        var anyRemoved = false
        for (id, r) in changes {
            if let text = r.d, let dto = SyncCoding.decode(SnoozeDTO.self, text) {
                let item = dto.mail
                snoozed.removeAll { $0.id == id }
                snoozed.append(item)
                persist(item)
                model?.inboxThreads.removeAll { (model?.groupKey(for: $0.id) ?? $0.id) == id || $0.id == id }
                applied.insert(id)
            } else if r.d == nil {
                if snoozed.contains(where: { $0.id == id }) {
                    snoozed.removeAll { $0.id == id }
                    try? FileManager.default.removeItem(at: Self.fileURL(for: id))
                    try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(id).json"))
                    if justSnoozed?.id == id { justSnoozed = nil }
                    anyRemoved = true
                }
                applied.insert(id)
            }
        }
        snoozed.sort { $0.unsnoozeAt < $1.unsnoozeAt }
        napping?.cancel()
        if anyRemoved, let model {
            Task { await model.refresh(quiet: true) }
        }
        return applied
    }

    private var processingRound = false
    private var napping: Task<Void, Never>?

    private func persist(_ item: SnoozedMail) {
        if let data = try? JSONEncoder().encode(item) {
            try? data.write(to: Self.fileURL(for: item.id), options: .atomic)
        }
    }
}

/// The "Snoozed until… Undo" bar for the main window.
struct SnoozeBar: View {
    @Environment(\.openWindow) private var openWindow
    let manager = SnoozeManager.shared

    var body: some View {
        if let q = manager.justSnoozed {
            HStack {
                Image(systemName: "moon.zzz").foregroundStyle(.tint)
                Text("Snoozed “\(q.subject.isEmpty ? "(no subject)" : q.subject)” until \(q.unsnoozeAt.formatted(date: .omitted, time: .shortened))")
                    .lineLimit(1)
                Spacer()
                Button("Unsnooze now") { manager.unsnoozeNow(q.id) }
                Button("Undo") {
                    if manager.unsnooze(q.id) != nil {
                        Task { await manager.model?.refresh() }
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .font(.callout)
            .padding(8)
            .background(.bar)
        }
    }
}

/// Snooze button for the toolbar (shows count of snoozed conversations).
struct SnoozeButton: View {
    @Environment(\.openWindow) private var openWindow
    let manager = SnoozeManager.shared
    @State private var open = false

    var body: some View {
        if !manager.snoozed.isEmpty {
            Button { open.toggle() } label: {
                Label("Snoozed (\(manager.snoozed.count))", systemImage: "moon.zzz")
            }
            .labelStyle(.titleAndIcon)
            .help("Conversations snoozed until later")
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Snoozed").font(.headline)
                    Text("These conversations are hidden until their time comes. They'll reappear in your Inbox automatically.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(manager.snoozed) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.subject.isEmpty ? "(no subject)" : item.subject).lineLimit(1)
                                Text("From \(item.from) · Returns \(item.unsnoozeAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                if let e = item.lastError {
                                    Text("Error: \(e)").font(.caption2).foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            Button("Unsnooze now") { manager.unsnoozeNow(item.id) }.controlSize(.small)
                        }
                    }
                }
                .padding()
                .frame(width: 440)
            }
        }
    }
}