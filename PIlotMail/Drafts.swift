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
    /// The copy in Gmail's Drafts folder (4.8), and which account it's in. nil = not copied (yet).
    var gmailID: String?
    var gmailAccount: String?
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

    // MARK: Copies in Gmail's Drafts folder (4.8)
    //
    // A few seconds after you stop typing, the draft is copied to the Drafts folder of the Gmail account
    // it's from, so you can see (and finish) it on the web or your phone. Pilot Mail's own copy stays the one
    // that counts: drafts started elsewhere don't come into Pilot Mail. Sending or discarding here deletes the
    // Gmail copy. iCloud drafts stay on this Mac. Settings → Compose → "Also keep drafts in Gmail".

    static let gmailKey = "draftsToGmail"
    static var gmailOn: Bool { UserDefaults.standard.object(forKey: gmailKey) as? Bool ?? true }

    /// Set by the main window, so drafts can reach the Gmail accounts.
    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var pendingSync: [UUID: Task<Void, Never>] = [:]
    /// Gmail copies whose local draft is gone but which couldn't be deleted yet (offline): retried later.
    @ObservationIgnored private var orphans: [(account: String, id: String)] = []

    private func scheduleGmailSync(_ id: UUID) {
        pendingSync[id]?.cancel()
        pendingSync[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            await self?.syncToGmail(id)
        }
    }

    private func gmail(_ account: String) -> GmailAPI? {
        model?.mail(account) as? GmailAPI
    }

    private func syncToGmail(_ id: UUID) async {
        pendingSync[id] = nil
        guard Self.gmailOn, model != nil, let item = drafts.first(where: { $0.id == id }) else { return }
        let d = item.draft
        // Moved to another account (or to iCloud): the old Gmail copy goes.
        if let oldAccount = item.gmailAccount, let oldID = item.gmailID, oldAccount != d.from {
            try? await gmail(oldAccount)?.deleteDraft(oldID)
            setGmail(id, nil, nil)
        }
        guard let api = gmail(d.from) else { return }        // iCloud: stays on this Mac
        let sig = Outgoing.shared.signature(d.signatureID)?.text
        let sameAccount = d.threadAccount == nil || d.threadAccount == d.from
        let raw = MIME.build(from: d.from, to: d.to, cc: d.cc, bcc: d.bcc, subject: d.subject,
                             body: d.finalBody(signature: sig), html: d.finalHTML(signature: sig),
                             inReplyTo: sameAccount ? d.inReplyTo : nil, references: sameAccount ? d.references : nil,
                             attachments: item.attachments)
        let thread = sameAccount ? d.threadID : nil
        do {
            var newID: String
            if let existing = drafts.first(where: { $0.id == id })?.gmailID {
                do { newID = try await api.updateDraft(existing, raw: raw, threadID: thread) }
                catch { newID = try await api.createDraft(raw: raw, threadID: thread) }   // deleted or sent on the web
            } else {
                newID = try await api.createDraft(raw: raw, threadID: thread)
            }
            // Sent or discarded while that was on its way: don't leave a copy behind.
            guard contains(id) else { try? await api.deleteDraft(newID); return }
            setGmail(id, newID, d.from)
        } catch {
            // Offline or Gmail busy: the next save tries again. Nothing to tell you; the draft is safe here.
        }
    }

    private func setGmail(_ id: UUID, _ gid: String?, _ account: String?) {
        guard let i = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts[i].gmailID = gid
        drafts[i].gmailAccount = account
        write(drafts[i])
    }

    private func deleteGmailCopy(of item: SavedDraft) {
        pendingSync[item.id]?.cancel()
        pendingSync[item.id] = nil
        guard let gid = item.gmailID, let account = item.gmailAccount else { return }
        Task { [weak self] in
            guard let self else { return }
            do { try await self.gmail(account)?.deleteDraft(gid) }
            catch { self.orphans.append((account, gid)) }
        }
    }

    /// Tries again to delete Gmail copies that couldn't be deleted before (called after each mail check).
    func retryOrphans() async {
        let list = orphans
        orphans = []
        for o in list {
            do { try await gmail(o.account)?.deleteDraft(o.id) } catch { orphans.append(o) }
        }
    }

    /// Switching the setting on copies every Gmail draft now; switching it off removes the Gmail copies.
    func gmailSettingChanged() {
        if Self.gmailOn {
            for d in drafts { scheduleGmailSync(d.id) }
        } else {
            for d in drafts where d.gmailID != nil {
                deleteGmailCopy(of: d)
                setGmail(d.id, nil, nil)
            }
        }
    }

    private func write(_ item: SavedDraft) {
        let url = Self.folder.appendingPathComponent("\(item.id.uuidString).json")
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(item) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Saves (or updates) a draft. The file is written off the main thread.
    func save(_ draft: ComposeDraft, attachments: [MIME.OutgoingAttachment]) {
        let old = drafts.first { $0.id == draft.id }
        if let old, old.draft == draft, old.attachments == attachments {
            // Nothing changed. If the Gmail copy never made it (offline before), try again.
            if Self.gmailOn, old.gmailAccount != draft.from, pendingSync[draft.id] == nil { scheduleGmailSync(draft.id) }
            return
        }
        let item = SavedDraft(draft: draft, attachments: attachments, savedAt: Date(),
                              gmailID: old?.gmailID, gmailAccount: old?.gmailAccount)
        drafts.removeAll { $0.id == draft.id }
        drafts.insert(item, at: 0)
        write(item)
        if Self.gmailOn { scheduleGmailSync(draft.id) }
    }

    /// After sending, or when you discard it.
    func remove(_ id: UUID) {
        if let item = drafts.first(where: { $0.id == id }) { deleteGmailCopy(of: item) }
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
