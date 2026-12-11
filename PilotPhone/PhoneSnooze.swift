import Foundation
import SwiftUI

/// Manages snoozed conversations on iPhone (shared types from OutgoingCore).
/// Conversations stay hidden from the inbox across refreshes/restarts until their unsnooze time, then return.
@MainActor
@Observable
final class PhoneSnooze {
    static let shared = PhoneSnooze()

    var snoozed: [SnoozedMail] = []
    var justSnoozed: SnoozedMail?

    var snoozedIDs: Set<String> { Set(snoozed.map(\.id)) }
    func isSnoozed(_ id: String) -> Bool { snoozedIDs.contains(id) }

    weak var model: PhoneModel?
    private var loopStarted = false
    private var processingRound = false
    private var napping: Task<Void, Never>?
    private var undoHideTask: Task<Void, Never>?

    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Snoozed", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static func safeName(_ id: String) -> String {
        id.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
    }

    private static func fileURL(for id: String) -> URL {
        folder.appendingPathComponent(safeName(id) + ".json")
    }

    func start(model: PhoneModel) {
        self.model = model
        guard !loopStarted else { return }
        loopStarted = true

        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        snoozed = files.compactMap { try? JSONDecoder().decode(SnoozedMail.self, from: Data(contentsOf: $0)) }
            .sorted { $0.unsnoozeAt < $1.unsnoozeAt }

        Task { await processDue() }

        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.processDue()
                let next = self?.snoozed.map(\.unsnoozeAt).min()
                let wait = next.map { min(max($0.timeIntervalSinceNow, 0.5), 60) } ?? 60
                let nap = Task { _ = try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(next == nil ? 10 : 0.5)) }
                self?.napping = nap
                await nap.value
            }
        }
    }

    func snooze(_ thread: MailThread, until: Date, showUndo: Bool = true) {
        guard let model else { return }

        let id = thread.id
        let item = SnoozedMail(
            id: id,
            account: thread.account,
            threadID: thread.threadID,
            subject: thread.subject,
            from: thread.from,
            fromAddress: thread.fromAddress,
            snippet: thread.snippet,
            unsnoozeAt: until,
            messageCount: thread.messageCount,
            date: thread.date
        )

        withAnimation {
            model.inbox.removeAll { $0.id == id }
        }
        model.hideFromInbox(id)
        model.updateBadge()

        snoozed.removeAll { $0.id == id }
        snoozed.append(item)
        snoozed.sort { $0.unsnoozeAt < $1.unsnoozeAt }
        persist(item)
        PhoneSync.shared.syncSoon(5)

        if showUndo {
            justSnoozed = item
            undoHideTask?.cancel()
            undoHideTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(6), tolerance: .seconds(0.5))
                if self?.justSnoozed?.id == item.id {
                    withAnimation { self?.justSnoozed = nil }
                }
            }
            UndoHistory.shared.record("Snoozed “\(item.subject)”") { [weak self] in
                self?.unsnoozeNow(item.id)
                return true
            }
        }
        napping?.cancel()
    }

    @discardableResult
    func unsnooze(_ id: String) -> SnoozedMail? {
        guard let i = snoozed.firstIndex(where: { $0.id == id }) else { return nil }
        let item = snoozed.remove(at: i)
        try? FileManager.default.removeItem(at: Self.fileURL(for: id))
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(id).json"))
        if justSnoozed?.id == id { justSnoozed = nil }
        model?.unhideFromInbox(id)
        PhoneSync.shared.syncSoon(5)
        return item
    }

    func unsnoozeNow(_ id: String) {
        guard unsnooze(id) != nil, let model else { return }
        Task { await model.refresh() }
    }

    private func processDue() async {
        guard let model else { return }
        guard !processingRound else { return }
        processingRound = true
        defer { processingRound = false }

        let now = Date()
        let due = snoozed.filter { $0.unsnoozeAt <= now }
        guard !due.isEmpty else { return }

        for item in due {
            snoozed.removeAll { $0.id == item.id }
            try? FileManager.default.removeItem(at: Self.fileURL(for: item.id))
            try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(item.id).json"))
            if justSnoozed?.id == item.id { justSnoozed = nil }
            model.unhideFromInbox(item.id)
        }
        PhoneSync.shared.syncSoon(5)
        await model.refresh()
    }

    /// Applies snooze changes arriving from PhoneSync (Mac or other devices).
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
                model?.inbox.removeAll { $0.id == id }
                model?.hideFromInbox(id)
                model?.updateBadge()
                applied.insert(id)
            } else if r.d == nil {
                if snoozed.contains(where: { $0.id == id }) {
                    snoozed.removeAll { $0.id == id }
                    try? FileManager.default.removeItem(at: Self.fileURL(for: id))
                    try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(id).json"))
                    if justSnoozed?.id == id { justSnoozed = nil }
                    model?.unhideFromInbox(id)
                    anyRemoved = true
                }
                applied.insert(id)
            }
        }
        snoozed.sort { $0.unsnoozeAt < $1.unsnoozeAt }
        napping?.cancel()
        if anyRemoved, let model {
            Task { await model.refresh() }
        }
        return applied
    }

    private func persist(_ item: SnoozedMail) {
        if let data = try? JSONEncoder().encode(item) {
            try? data.write(to: Self.fileURL(for: item.id), options: .atomic)
        }
    }
}

/// The "Snoozed until… Undo" bar for iPhone (auto-hides after 6 seconds, no 1s polling timer).
struct PhoneSnoozeBar: View {
    let manager = PhoneSnooze.shared

    var body: some View {
        if let q = manager.justSnoozed {
            HStack(spacing: 8) {
                Image(systemName: "moon.zzz").foregroundStyle(Color.accentColor)
                Text("Snoozed until \(q.unsnoozeAt.formatted(date: .omitted, time: .shortened))")
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Undo") {
                    if manager.unsnooze(q.id) != nil {
                        Task { await manager.model?.refresh() }
                    }
                }
                .bold()
            }
            .font(.subheadline)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: Capsule())
            .padding(.horizontal)
            .padding(.bottom, 8)
        }
    }
}

/// Snooze toolbar button for iPhone, opening a native sheet.
struct PhoneSnoozeButton: View {
    let manager = PhoneSnooze.shared
    @State private var open = false

    var body: some View {
        if !manager.snoozed.isEmpty {
            Button { open = true } label: {
                Image(systemName: "moon.zzz")
            }
            .accessibilityLabel("Snoozed (\(manager.snoozed.count))")
            .sheet(isPresented: $open) {
                NavigationStack {
                    List {
                        Section {
                            Text("Snoozed conversations stay hidden until their time comes, then return to your Inbox.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Section("Snoozed (\(manager.snoozed.count))") {
                            ForEach(manager.snoozed) { item in
                                HStack(alignment: .top) {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.subject.isEmpty ? "(no subject)" : item.subject)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(1)
                                        Text("From \(item.from) · \(item.unsnoozeAt.formatted(date: .abbreviated, time: .shortened))")
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    }
                                    Spacer()
                                    Button("Unsnooze") { manager.unsnoozeNow(item.id) }
                                        .buttonStyle(.bordered)
                                        .controlSize(.small)
                                }
                            }
                        }
                    }
                    .navigationTitle("Snoozed")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { open = false } }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }
}
