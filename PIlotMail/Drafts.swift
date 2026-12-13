import SwiftUI
import AppKit

// MARK: - Saved drafts (4.6)
//
// Whatever you're writing is saved on this Mac a second after you stop typing, and again when the
// window closes. Close the window, quit, or even crash, and it's waiting under Drafts in the sidebar
// (and in ⌘K). Sending or discarding a message removes its draft. Attachments are kept too.
// One file per draft in ~/Library/Application Support/PilotMail/Drafts.

/// (6.0) A draft on a mail server: in Gmail's Drafts, or in iCloud's Drafts folder.
struct RemoteDraft: Sendable, Equatable {
    let id: String
    /// Changes whenever the draft is edited (Gmail: its message ID; iCloud: each version is a new email).
    let version: String
}

/// A draft's contents, for bringing it into Pilot Mail.
struct RemoteDraftContent: Sendable {
    let message: MailMessage
    let text: String?              // its plain-text version, if it has one
    let bcc: String
    let replyThreadID: String?     // the conversation it answers, if it's a reply
}

/// What Gmail and iCloud both offer for drafts.
protocol DraftServer: Sendable {
    func createDraft(raw: String, threadID: String?) async throws -> RemoteDraft
    func updateDraft(_ id: String, raw: String, threadID: String?) async throws -> RemoteDraft
    func deleteDraft(_ id: String) async throws
    func listDrafts() async throws -> (drafts: [RemoteDraft], complete: Bool)
    func fetchDraft(_ id: String) async throws -> RemoteDraftContent
    func attachment(messageID: String, attachmentID: String) async throws -> Data
}

extension GmailAPI: DraftServer {}
extension IMAPService: DraftServer {}

struct SavedDraft: Codable, Identifiable {
    var draft: ComposeDraft
    var attachments: [MIME.OutgoingAttachment]
    var savedAt: Date
    /// The copy on the mail server (4.8 Gmail, 6.0 iCloud too), and which account it's in. nil = not copied (yet).
    /// (The names are from 4.8, when only Gmail had copies; renaming them would lose your saved drafts.)
    var gmailID: String?
    var gmailAccount: String?
    /// (6.0) The server copy's version when we last sent or brought it in, and which save that was.
    var remoteVersion: String?
    var syncedAt: Date?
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

/// A draft edited both on this Mac (unsynced or open) and on the server from another device.
struct DraftConflict: Identifiable {
    let id: UUID
    let draftID: UUID
    let title: String
    let account: String
    let remote: RemoteDraft
    let remoteContent: RemoteDraftContent
    let remoteAttachments: [MIME.OutgoingAttachment]
    let detectedAt: Date
}

@MainActor @Observable
final class DraftStore {
    static let shared = DraftStore()

    private(set) var drafts: [SavedDraft] = []           // newest first
    private(set) var conflicts: [DraftConflict] = []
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

    // MARK: Copies on the mail server (4.8 Gmail; 6.0 iCloud too, and both ways)
    //
    // A few seconds after you stop typing, the draft is copied to the Drafts folder of the account it's from
    // (Gmail or iCloud), so you can see and finish it on the web, your phone, or in Apple Mail. Sending or
    // discarding here deletes that copy.
    //
    // (6.0) It works the other way too. After each mail check (at most once a minute), Pilot Mail looks at each
    // account's Drafts: drafts started elsewhere appear here; ones changed elsewhere are updated here; ones sent
    // or deleted elsewhere go from here. A draft is only changed from elsewhere when its window isn't open and you
    // haven't changed it here since it was last copied: your own unsent changes always win.
    // Settings → Compose → "Keep drafts in Gmail and iCloud too".

    static let gmailKey = "draftsToGmail"           // (the name from 4.8; covers iCloud too now)
    static var gmailOn: Bool { UserDefaults.standard.object(forKey: gmailKey) as? Bool ?? true }

    /// Set by the main window, so drafts can reach the accounts.
    @ObservationIgnored weak var model: AppModel?
    @ObservationIgnored private var pendingSync: [UUID: Task<Void, Never>] = [:]
    /// Server copies whose local draft is gone but which couldn't be deleted yet (offline): retried later.
    @ObservationIgnored private var orphans: [(account: String, id: String)] = []
    /// (4.8.4) Drafts being copied right now, and ones changed again meanwhile. One copy at a time,
    /// so a slow connection can't leave two copies of the same draft on the server.
    @ObservationIgnored private var syncing: Set<UUID> = []
    @ObservationIgnored private var syncAgain: Set<UUID> = []
    /// (6.0) Copies we deleted or replaced ("account|id"), so a look at the server meanwhile can't bring them back.
    @ObservationIgnored private var gone: Set<String> = []
    @ObservationIgnored private var pushes = 0
    @ObservationIgnored private var pulling = false
    @ObservationIgnored private var lastPull = Date.distantPast

    private func scheduleGmailSync(_ id: UUID) {
        pendingSync[id]?.cancel()
        pendingSync[id] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4), tolerance: .seconds(1))
            guard !Task.isCancelled else { return }
            await self?.syncToServer(id)
        }
    }

    private func server(_ account: String) -> DraftServer? {
        model?.mail(account) as? DraftServer
    }

    private func syncToServer(_ id: UUID) async {
        pendingSync[id] = nil
        guard !syncing.contains(id) else { syncAgain.insert(id); return }
        syncing.insert(id)
        await copyToServer(id)
        syncing.remove(id)
        if syncAgain.remove(id) != nil, contains(id) { await syncToServer(id) }
    }

    private func copyToServer(_ id: UUID) async {
        guard Self.gmailOn, model != nil, let item = drafts.first(where: { $0.id == id }) else { return }
        pushes += 1
        let d = item.draft
        // Moved to another account: the old copy goes.
        if let oldAccount = item.gmailAccount, let oldID = item.gmailID, oldAccount != d.from {
            gone.insert("\(oldAccount)|\(oldID)")
            try? await server(oldAccount)?.deleteDraft(oldID)
            setRemote(id, nil, nil, version: nil, syncedAt: nil)
        }
        guard let api = server(d.from) else { return }
        let sig = Outgoing.shared.signature(d.signatureID)?.text
        let sameAccount = d.threadAccount == nil || d.threadAccount == d.from
        let raw = MIME.build(from: d.from, to: d.to, cc: d.cc, bcc: d.bcc, subject: d.subject,
                             body: d.finalBody(signature: sig), html: d.finalHTML(signature: sig),
                             inReplyTo: sameAccount ? d.inReplyTo : nil, references: sameAccount ? d.references : nil,
                             attachments: item.attachments)
        let thread = sameAccount ? d.threadID : nil
        do {
            var r: RemoteDraft
            let existing = drafts.first(where: { $0.id == id })?.gmailID
            if let existing {
                do { r = try await api.updateDraft(existing, raw: raw, threadID: thread) }
                catch {
                    // Deleted or sent elsewhere (or Gmail said no): a fresh copy, and the old one goes if it's still there.
                    r = try await api.createDraft(raw: raw, threadID: thread)
                    gone.insert("\(d.from)|\(existing)")
                    try? await api.deleteDraft(existing)
                }
                if r.id != existing { gone.insert("\(d.from)|\(existing)") }      // iCloud: each version is a new email
            } else {
                r = try await api.createDraft(raw: raw, threadID: thread)
            }
            // Sent or discarded while that was on its way: don't leave a copy behind.
            guard contains(id) else {
                gone.insert("\(d.from)|\(r.id)")
                try? await api.deleteDraft(r.id)
                return
            }
            setRemote(id, r.id, d.from, version: r.version, syncedAt: item.savedAt)
        } catch {
            // Offline or the server is busy: the next save tries again. Nothing to tell you; the draft is safe here.
        }
    }

    private func setRemote(_ id: UUID, _ rid: String?, _ account: String?, version: String?, syncedAt: Date?) {
        guard let i = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts[i].gmailID = rid
        drafts[i].gmailAccount = account
        drafts[i].remoteVersion = version
        drafts[i].syncedAt = syncedAt
        write(drafts[i])
    }

    private func deleteGmailCopy(of item: SavedDraft) {
        pendingSync[item.id]?.cancel()
        pendingSync[item.id] = nil
        guard let gid = item.gmailID, let account = item.gmailAccount else { return }
        gone.insert("\(account)|\(gid)")
        Task { [weak self] in
            guard let self else { return }
            do { try await self.server(account)?.deleteDraft(gid) }
            catch { self.orphans.append((account, gid)) }
        }
    }

    /// Tries again to delete server copies that couldn't be deleted before (called after each mail check).
    func retryOrphans() async {
        let list = orphans
        orphans = []
        for o in list {
            do { try await server(o.account)?.deleteDraft(o.id) } catch { orphans.append(o) }
        }
    }

    /// (6.0) Switching the setting on copies every draft now and looks for drafts from elsewhere.
    /// Switching it off just pauses: nothing is deleted anywhere, and switching it back on carries on.
    func gmailSettingChanged() {
        if Self.gmailOn {
            for d in drafts { scheduleGmailSync(d.id) }
            lastPull = .distantPast
            Task { try? await Task.sleep(for: .seconds(6), tolerance: .seconds(2)); await pullFromServers() }
        } else {
            for (_, t) in pendingSync { t.cancel() }
            pendingSync = [:]
        }
    }

    // MARK: Drafts from elsewhere (6.0)

    /// Not open, not waiting to be copied, and not changed here since it was last copied.
    private func isQuiet(_ d: SavedDraft) -> Bool {
        openWindows[d.id] == nil && pendingSync[d.id] == nil && !syncing.contains(d.id)
            && (d.syncedAt.map { d.savedAt <= $0 } ?? false)
    }

    /// Looks at each account's Drafts on the server (after each mail check, at most once a minute).
    func pullFromServers() async {
        guard Self.gmailOn, let model, !pulling, Date().timeIntervalSince(lastPull) > 60 else { return }
        pulling = true
        defer { pulling = false; lastPull = Date() }
        for account in model.accounts.map(\.email) {
            guard let svc = server(account) else { continue }
            let before = pushes
            guard syncing.isEmpty, let list = try? await svc.listDrafts() else { continue }
            guard syncing.isEmpty, pushes == before else { continue }       // a copy went up meanwhile: next time
            let remote = Dictionary(list.drafts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })

            // Changed, sent or deleted elsewhere.
            for d in drafts where d.gmailAccount == account {
                guard let gid = d.gmailID else { continue }
                if let r = remote[gid], (d.remoteVersion ?? "").isEmpty {
                    // Copied before 6.0: remember the version it has now.
                    if openWindows[d.id] == nil && pendingSync[d.id] == nil && !syncing.contains(d.id) {
                        setRemote(d.id, gid, account, version: r.version, syncedAt: d.savedAt)
                    }
                    continue
                }
                if !isQuiet(d) {
                    if let r = remote[gid], !r.version.isEmpty, r.version != d.remoteVersion,
                       !conflicts.contains(where: { $0.draftID == d.id && $0.remote.version == r.version }),
                       let c = try? await svc.fetchDraft(r.id),
                       let atts = await attachments(of: c.message, from: svc) {
                        let remoteDraft = Self.compose(c, account: account, into: d.draft)
                        let differs = remoteDraft.subject != d.draft.subject
                            || remoteDraft.body != d.draft.body
                            || remoteDraft.to != d.draft.to
                            || remoteDraft.cc != d.draft.cc
                        if differs {
                            conflicts.removeAll { $0.draftID == d.id }
                            conflicts.append(DraftConflict(
                                id: UUID(),
                                draftID: d.id,
                                title: d.title,
                                account: account,
                                remote: r,
                                remoteContent: c,
                                remoteAttachments: atts,
                                detectedAt: Date()
                            ))
                        }
                    }
                    continue
                }
                if let r = remote[gid] {
                    if !r.version.isEmpty, r.version != d.remoteVersion { await adopt(r, into: d.id, from: svc, account: account) }
                } else if list.complete, !gone.contains("\(account)|\(gid)") {
                    forget(d.id)
                }
            }

            // Started elsewhere (the newest 25 at a time).
            let known = Set(drafts.compactMap { $0.gmailAccount == account ? $0.gmailID : nil })
            var brought = 0
            for r in list.drafts where !known.contains(r.id) && !gone.contains("\(account)|\(r.id)") {
                guard brought < 25 else { break }
                if await bringIn(r, from: svc, account: account) { brought += 1 }
            }
        }
    }

    private func bringIn(_ r: RemoteDraft, from svc: DraftServer, account: String) async -> Bool {
        guard let c = try? await svc.fetchDraft(r.id), let atts = await attachments(of: c.message, from: svc) else { return false }
        // Checked again: things may have moved on while it downloaded.
        guard !drafts.contains(where: { $0.gmailAccount == account && $0.gmailID == r.id }),
              !gone.contains("\(account)|\(r.id)") else { return false }
        let when = min(c.message.date, Date())
        insert(SavedDraft(draft: Self.compose(c, account: account, into: nil), attachments: atts, savedAt: when,
                          gmailID: r.id, gmailAccount: account, remoteVersion: r.version, syncedAt: when))
        return true
    }

    private func adopt(_ r: RemoteDraft, into id: UUID, from svc: DraftServer, account: String) async {
        guard let c = try? await svc.fetchDraft(r.id), let atts = await attachments(of: c.message, from: svc),
              let i = drafts.firstIndex(where: { $0.id == id }), isQuiet(drafts[i]) else { return }
        let when = max(drafts[i].savedAt, min(c.message.date, Date()))
        let item = SavedDraft(draft: Self.compose(c, account: account, into: drafts[i].draft), attachments: atts, savedAt: when,
                              gmailID: r.id, gmailAccount: account, remoteVersion: r.version, syncedAt: when)
        drafts.remove(at: i)
        insert(item)
    }

    private func attachments(of m: MailMessage, from svc: DraftServer) async -> [MIME.OutgoingAttachment]? {
        var out: [MIME.OutgoingAttachment] = []
        for a in m.attachments {
            guard let data = try? await svc.attachment(messageID: a.messageID, attachmentID: a.attachmentID) else { return nil }
            out.append(MIME.OutgoingAttachment(filename: a.filename, data: data))
        }
        return out
    }

    /// A draft from the server, ready to carry on writing. Its text already has any signature and quoted email
    /// in it, so those aren't added again.
    private static func compose(_ c: RemoteDraftContent, account: String, into old: ComposeDraft?) -> ComposeDraft {
        let m = c.message
        var d = old ?? ComposeDraft(from: account)
        d.from = account
        d.to = m.to
        d.cc = m.cc
        d.bcc = c.bcc
        d.subject = m.subject == "(no subject)" ? "" : m.subject
        d.body = (c.text ?? MIME.plainText(m.html)).replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .newlines)
        d.richBody = nil
        d.quote = ""
        d.quoteHTML = nil          // (8.2) it's already in the text
        d.leaveOutQuote = nil
        d.signatureID = nil
        d.signatureChosen = true
        d.references = m.references.isEmpty ? nil : m.references
        d.inReplyTo = RawMIME.ids(in: m.references).last.map { "<\($0)>" }
        d.threadID = c.replyThreadID
        d.threadAccount = c.replyThreadID == nil ? nil : account
        return d
    }

    /// Adds a draft in date order (newest first) and saves it.
    private func insert(_ item: SavedDraft) {
        let at = drafts.firstIndex { $0.savedAt < item.savedAt } ?? drafts.count
        drafts.insert(item, at: at)
        write(item)
    }

    /// Removes a draft from this Mac only (it was sent or deleted elsewhere).
    private func forget(_ id: UUID) {
        conflicts.removeAll { $0.draftID == id }
        drafts.removeAll { $0.id == id }
        let url = Self.folder.appendingPathComponent("\(id.uuidString).json")
        Self.io.async { try? FileManager.default.removeItem(at: url) }
    }

    func conflict(for draftID: UUID) -> DraftConflict? {
        conflicts.first { $0.draftID == draftID }
    }

    /// Resolves a sync conflict by keeping the version on this Mac and pushing it to the server.
    func keepLocal(_ conflict: DraftConflict) {
        conflicts.removeAll { $0.id == conflict.id }
        if Self.gmailOn, contains(conflict.draftID) {
            scheduleGmailSync(conflict.draftID)
        }
    }

    /// Resolves a sync conflict by adopting the version from the server.
    func keepServer(_ conflict: DraftConflict) {
        conflicts.removeAll { $0.id == conflict.id }
        guard let i = drafts.firstIndex(where: { $0.id == conflict.draftID }) else { return }
        pendingSync[conflict.draftID]?.cancel()
        pendingSync[conflict.draftID] = nil
        let when = max(drafts[i].savedAt, min(conflict.remoteContent.message.date, Date()))
        let adopted = SavedDraft(
            draft: Self.compose(conflict.remoteContent, account: conflict.account, into: drafts[i].draft),
            attachments: conflict.remoteAttachments,
            savedAt: when,
            gmailID: conflict.remote.id,
            gmailAccount: conflict.account,
            remoteVersion: conflict.remote.version,
            syncedAt: when
        )
        drafts.remove(at: i)
        insert(adopted)
    }

    // MARK: Saving

    /// (4.8.4) Saving and deleting draft files take turns, in order, so a save still on its way can't
    /// bring back a draft you just discarded.
    private static let io = DispatchQueue(label: "PilotMail.drafts", qos: .utility)

    private func write(_ item: SavedDraft) {
        let url = Self.folder.appendingPathComponent("\(item.id.uuidString).json")
        Self.io.async {
            if let data = try? JSONEncoder().encode(item) { try? data.write(to: url, options: .atomic) }
        }
    }

    /// Saves (or updates) a draft. The file is written off the main thread.
    func save(_ draft: ComposeDraft, attachments: [MIME.OutgoingAttachment]) {
        let old = drafts.first { $0.id == draft.id }
        if let old, old.draft == draft, old.attachments == attachments {
            // Nothing changed. If the server copy never made it (offline before), try again.
            if Self.gmailOn, old.gmailAccount != draft.from, pendingSync[draft.id] == nil { scheduleGmailSync(draft.id) }
            return
        }
        let item = SavedDraft(draft: draft, attachments: attachments, savedAt: Date(),
                              gmailID: old?.gmailID, gmailAccount: old?.gmailAccount,
                              remoteVersion: old?.remoteVersion, syncedAt: old?.syncedAt)
        drafts.removeAll { $0.id == draft.id }
        drafts.insert(item, at: 0)
        write(item)
        if Self.gmailOn { scheduleGmailSync(draft.id) }
    }

    /// After sending, or when you discard it.
    func remove(_ id: UUID) {
        conflicts.removeAll { $0.draftID == id }
        if let item = drafts.first(where: { $0.id == id }) { deleteGmailCopy(of: item) }
        drafts.removeAll { $0.id == id }
        let url = Self.folder.appendingPathComponent("\(id.uuidString).json")
        Self.io.async { try? FileManager.default.removeItem(at: url) }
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
            VStack(alignment: .leading, spacing: 4) {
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
                .help("Carry on writing")

                if let conflict = store.conflict(for: d.id) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text("Edited on another device")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                        HStack(spacing: 6) {
                            Button("Keep Mac") { store.keepLocal(conflict) }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            Button("Keep Server") { store.keepServer(conflict) }
                                .buttonStyle(.borderedProminent)
                                .tint(.orange)
                                .controlSize(.mini)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .padding(.leading, 22)
                }
            }
            .padding(.vertical, 2).padding(.horizontal, 6)
            .listRowInsets(EdgeInsets(top: 0, leading: 4, bottom: 0, trailing: 4))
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
