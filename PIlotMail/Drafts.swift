import SwiftUI
import AppKit

// MARK: - Saved drafts (4.6)
//
// Whatever you're writing is saved on this Mac a second after you stop typing, and again when the
// window closes. Close the window, quit, or even crash, and it's waiting under Drafts in the sidebar
// (and in ⌘K). Sending or discarding a message removes its draft. Attachments are kept too.
// One file per draft in ~/Library/Application Support/PilotMail/Drafts. They aren't copied to Gmail's
// Drafts folder.

struct SavedDraft: Codable, Identifiable {
    var draft: ComposeDraft
    var attachments: [MIME.OutgoingAttachment]
    var savedAt: Date
    var id: UUID { draft.id }

    var title: String {
        let s = draft.subject.trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? "(No subject)" : s
    }

    /// "To Sam · 4:51 PM" (or "No recipient yet").
    var detail: String {
        let to = draft.to.split(separator: ",").first.map { MIME.displayName(String($0)) } ?? ""
        let who = to.isEmpty ? "No recipient yet" : "To \(to)"
        let when = Calendar.current.isDateInToday(savedAt)
            ? savedAt.formatted(date: .omitted, time: .shortened)
            : savedAt.formatted(.dateTime.month(.abbreviated).day())
        return "\(who) · \(when)"
    }
}

@MainActor @Observable
final class DraftStore {
    static let shared = DraftStore()

    private(set) var drafts: [SavedDraft] = []           // newest first
    /// Drafts whose window is open right now (so clicking one brings that window forward instead of opening a second).
    @ObservationIgnored private var openWindows: [UUID: () -> Void] = [:]

    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Drafts", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private init() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        drafts = files
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(SavedDraft.self, from: Data(contentsOf: $0)) }
            .sorted { $0.savedAt > $1.savedAt }
    }

    func contains(_ id: UUID) -> Bool { drafts.contains { $0.id == id } }

    /// Saves (or updates) a draft. The file is written off the main thread.
    func save(_ draft: ComposeDraft, attachments: [MIME.OutgoingAttachment]) {
        let item = SavedDraft(draft: draft, attachments: attachments, savedAt: Date())
        drafts.removeAll { $0.id == draft.id }
        drafts.insert(item, at: 0)
        let url = Self.folder.appendingPathComponent("\(draft.id.uuidString).json")
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(item) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// After sending, or when you discard it.
    func remove(_ id: UUID) {
        drafts.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(id.uuidString).json"))
    }

    // Which drafts have a window open.
    func opened(_ id: UUID, bringForward: @escaping () -> Void) { openWindows[id] = bringForward }
    func closed(_ id: UUID) { openWindows[id] = nil }

    /// Opens a saved draft for editing, or brings its window forward if it's already open.
    func reopen(_ d: SavedDraft, openWindow: OpenWindowAction) {
        if let front = openWindows[d.id] { front(); return }
        if !d.attachments.isEmpty { Outgoing.shared.returnedAttachments[d.id] = d.attachments }
        openWindow(value: d.draft)
    }
}

/// The sidebar's Drafts rows: click to carry on writing, right-click to delete.
struct DraftRows: View {
    @Environment(\.openWindow) private var openWindow
    private var store = DraftStore.shared
    @State private var confirmDelete: SavedDraft?

    var body: some View {
        ForEach(store.drafts) { d in
            Button { store.reopen(d, openWindow: openWindow) } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Label(d.title, systemImage: "pencil.and.list.clipboard").lineLimit(1)
                    Text(d.detail)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .padding(.leading, 26)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, 2).padding(.horizontal, 6)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
            .help("Carry on writing")
            .contextMenu {
                Button("Open") { store.reopen(d, openWindow: openWindow) }
                Button("Delete Draft…", role: .destructive) { confirmDelete = d }
            }
        }
        .confirmationDialog("Delete this draft?", isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                            presenting: confirmDelete) { d in
            Button("Delete “\(d.title)”", role: .destructive) { store.remove(d.id) }
        } message: { _ in
            Text("This can't be undone.")
        }
    }
}

/// Holds on (weakly) to a compose window, so its draft can bring it to the front.
final class HostWindow {
    weak var window: NSWindow?
}

/// Finds the window a view is in, so a draft's window can be brought to the front.
struct HostWindowReader: NSViewRepresentable {
    let found: (NSWindow?) -> Void
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async { [weak v] in found(v?.window) }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
