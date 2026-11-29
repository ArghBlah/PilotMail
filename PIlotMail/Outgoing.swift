import Foundation
import SwiftUI

/// An email signature you write in Settings → Compose.
struct Signature: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    var name: String
    var text: String
}

/// A message waiting to be sent (delayed send / Send Later). Kept on disk so it survives quitting.
struct ScheduledSend: Codable, Identifiable {
    var id = UUID().uuidString
    let account: String
    let raw: String              // the finished email, ready for Gmail
    let threadID: String?
    var sendAt: Date
    let subject: String
    let to: String
    let draft: ComposeDraft      // so "Undo" can reopen it for editing
    let attachments: [MIME.OutgoingAttachment]
    var lastError: String?
    var archiveThread: String? = nil   // (7.8) Send & Archive: "account|threadID" to archive once it has gone
}

/// Delay choices for Settings → Compose.
enum SendDelay: Int, CaseIterable, Identifiable {
    case off = 0, s10 = 10, s30 = 30, m1 = 60, m2 = 120, m5 = 300
    var id: Int { rawValue }
    var label: String {
        switch self {
        case .off: return "Off (send right away)"
        case .s10: return "10 seconds"
        case .s30: return "30 seconds"
        case .m1: return "1 minute"
        case .m2: return "2 minutes"
        case .m5: return "5 minutes"
        }
    }
}

/// Signatures and the outbox (delayed / scheduled sending).
@MainActor
@Observable
final class Outgoing {
    static let shared = Outgoing()
    static let sendArchiveKey = "sendArchiveDefault"      // (7.8)

    // MARK: Signatures

    var signatures: [Signature] = Outgoing.loadJSON("signatures") ?? [] {
        didSet { Outgoing.saveJSON(signatures, "signatures") }
    }
    /// Which signature each account uses by default (account email → signature ID).
    var defaultSignature: [String: String] = Outgoing.loadJSON("defaultSignature") ?? [:] {
        didSet { Outgoing.saveJSON(defaultSignature, "defaultSignature") }
    }

    func signature(_ id: String?) -> Signature? { signatures.first { $0.id == id } }
    func defaultSignatureID(for account: String) -> String? {
        guard let id = defaultSignature[account], signature(id) != nil else { return nil }
        return id
    }

    // MARK: Delayed sending

    var delaySeconds: Int = UserDefaults.standard.integer(forKey: "sendDelay") {
        didSet { UserDefaults.standard.set(delaySeconds, forKey: "sendDelay") }
    }
    var outbox: [ScheduledSend] = []
    /// The message just queued with the global delay, for the "Sending in… Undo" bar.
    var justQueued: ScheduledSend?
    /// Attachments to hand back to a compose window reopened by Undo/Edit.
    var returnedAttachments: [UUID: [MIME.OutgoingAttachment]] = [:]

    private weak var model: AppModel?
    private var loopStarted = false

    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Loads the outbox and sends each email when it's due. Anything overdue (e.g. the Mac was off) goes out right away.
    func start(model: AppModel) {
        self.model = model
        guard !loopStarted else { return }
        loopStarted = true
        let files = (try? FileManager.default.contentsOfDirectory(at: Outgoing.folder, includingPropertiesForKeys: nil)) ?? []
        outbox = files.compactMap { try? JSONDecoder().decode(ScheduledSend.self, from: Data(contentsOf: $0)) }
            .sorted { $0.sendAt < $1.sendAt }
        // (8.5) Sleeps until the next email is due (or a minute, if the Outbox is empty), instead of
        // waking every 3 seconds all day. Queuing or Send Now wakes it straight away.
        Task {
            while true {
                await sendDue()
                let next = outbox.map(\.sendAt).min()
                let wait = next.map { min(max($0.timeIntervalSinceNow, 0.5), 60) } ?? 60
                let nap = Task { _ = try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(next == nil ? 10 : 0.5)) }
                napping = nap
                await nap.value
            }
        }
    }

    func queue(_ item: ScheduledSend, showUndo: Bool) {
        outbox.append(item)
        outbox.sort { $0.sendAt < $1.sendAt }
        persist(item)
        if showUndo { justQueued = item }
        napping?.cancel()          // (8.5) wake the Outbox so it knows when this one is due
    }

    /// Takes a message out of the outbox (for Undo / Edit). Returns it so its draft can be reopened.
    @discardableResult
    func cancel(_ id: String) -> ScheduledSend? {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return nil }
        let item = outbox.remove(at: i)
        try? FileManager.default.removeItem(at: Outgoing.folder.appendingPathComponent("\(id).json"))
        if justQueued?.id == id { justQueued = nil }
        returnedAttachments[item.draft.id] = item.attachments
        return item
    }

    func sendNow(_ id: String) {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[i].sendAt = Date()
        napping?.cancel()          // (8.5) wakes the Outbox, which sends it now
    }

    private func sendDue() async {
        guard let model else { return }
        // (8.3) Only one round at a time. The 3-second loop and Send Now could otherwise overlap, and the
        // same email go out twice while the first send was still talking to the server.
        guard !sendingRound else { return }
        sendingRound = true
        defer { sendingRound = false }
        let due = outbox.filter { $0.sendAt <= Date() }
        for item in due {
            guard let svc = model.mail(item.account) else { continue }
            do {
                try await svc.send(raw: item.raw, threadID: item.threadID)
                outbox.removeAll { $0.id == item.id }
                try? FileManager.default.removeItem(at: Outgoing.folder.appendingPathComponent("\(item.id).json"))
                if justQueued?.id == item.id { justQueued = nil }
                model.noteSent(item.draft, threadID: item.threadID)      // (8.3) contacts and Waiting On, now it has gone
                if let key = item.archiveThread { await model.archiveAfterSending(key) }     // (7.8)
                if let t = item.threadID {
                    let key = "\(item.account)|\(t)"
                    model.messageCache[key] = nil
                    MessageCache.remove(key)
                }
            } catch {
                // Try again in a minute (e.g. no internet right now).
                if let i = outbox.firstIndex(where: { $0.id == item.id }) {
                    outbox[i].lastError = error.localizedDescription
                    ProblemLog.shared.note("Sending", "\"\(item.subject)\" to \(item.to): \(error.localizedDescription). Trying again in a minute.")      // (8.1)
                    outbox[i].sendAt = Date().addingTimeInterval(60)
                    persist(outbox[i])
                }
            }
        }
    }

    private var sendingRound = false      // (8.3)
    private var napping: Task<Void, Never>?      // (8.5) the Outbox's sleep between rounds

    private func persist(_ item: ScheduledSend) {
        if let data = try? JSONEncoder().encode(item) {
            try? data.write(to: Outgoing.folder.appendingPathComponent("\(item.id).json"), options: .atomic)
        }
    }

    // MARK: Helpers

    private static func loadJSON<T: Decodable>(_ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private static func saveJSON<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }
}

/// The "Sending in 10s · Undo" bar, and the Outbox button, for the main window.
struct OutboxBar: View {
    @Environment(\.openWindow) private var openWindow
    let outgoing = Outgoing.shared

    var body: some View {
        if let q = outgoing.justQueued {
            TimelineView(.periodic(from: .now, by: 1)) { tl in
                let left = max(0, Int(q.sendAt.timeIntervalSince(tl.date)))
                HStack {
                    Image(systemName: "paperplane").foregroundStyle(.tint)
                    Text("Sending “\(q.subject.isEmpty ? "(no subject)" : q.subject)” in \(left)s")
                    Spacer()
                    Button("Send now") { outgoing.sendNow(q.id) }
                    Button("Undo") {
                        if let item = outgoing.cancel(q.id) { openWindow(value: item.draft) }
                    }
                    .buttonStyle(.borderedProminent)
                }
                .font(.callout)
                .padding(8)
                .background(.bar)
            }
        }
    }
}

struct OutboxButton: View {
    @Environment(\.openWindow) private var openWindow
    let outgoing = Outgoing.shared
    @State private var open = false

    var body: some View {
        if !outgoing.outbox.isEmpty {
            Button { open.toggle() } label: {
                Label("Outbox (\(outgoing.outbox.count))", systemImage: "tray.and.arrow.up")
            }
            .labelStyle(.titleAndIcon)
            .help("Messages waiting to be sent")
            .popover(isPresented: $open) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Outbox").font(.headline)
                    Text("Sends only while your Mac is on and Pilot Mail is running. Anything missed goes out as soon as Pilot Mail opens.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(outgoing.outbox) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.subject.isEmpty ? "(no subject)" : item.subject).lineLimit(1)
                                Text("To \(item.to) · \(item.sendAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                if let e = item.lastError {
                                    Text("Didn't send yet: \(e). Trying again shortly.").font(.caption2).foregroundStyle(.orange)
                                }
                            }
                            Spacer()
                            Button("Send now") { outgoing.sendNow(item.id) }.controlSize(.small)
                            Button("Edit") {
                                if let i = outgoing.cancel(item.id) { openWindow(value: i.draft) }
                                open = false
                            }
                            .controlSize(.small)
                        }
                    }
                }
                .padding()
                .frame(width: 440)
            }
        }
    }
}

/// Settings → Compose: signatures and sending delay.
struct ComposeSettings: View {
    @Environment(AppModel.self) private var model
    @Bindable var outgoing = Outgoing.shared
    @State private var selected: String?
    @AppStorage(DraftStore.gmailKey) private var draftsToGmail = true
    @AppStorage("composePlain") private var composePlain = false
    @AppStorage(Outgoing.sendArchiveKey) private var sendArchive = false     // (7.8)

    var body: some View {
        Form {
            // (7.8)
            Section("Replies") {
                Toggle("Make Send & Archive the main button when replying", isOn: $sendArchive)
                Text("Replies get a Send & Archive button next to Send: your reply goes, and the conversation leaves the Inbox, all in one go. With this on, ⌘Return does Send & Archive and ⇧⌘Return just sends. With it off, it's the other way round. With a sending delay, the conversation leaves once the message has actually gone, so Undo still works.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Format") {
                Toggle("Write new emails in plain text", isOn: $composePlain)
                Text("Each message can still switch with the Rich Text / Plain Text buttons above where you type. Rich text keeps bold, italics, lists and links. Email has no RTF format of its own, so every mail app (Apple Mail and Gmail included) sends it as HTML, with a plain-text copy for apps that can't show it. Plain text sends just the words.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Drafts") {
                Toggle("Keep drafts in Gmail and iCloud too", isOn: $draftsToGmail)
                    .onChange(of: draftsToGmail) { DraftStore.shared.gmailSettingChanged() }
                Text("Drafts are always saved on this Mac. With this on, they also go to the Drafts folder of the account you're writing from (Gmail or iCloud), a few seconds after you stop typing, so you can finish them on the web, your phone or in Apple Mail. It works the other way too: drafts you start or change there show up here, and ones you send or delete there go from here. Your changes here always win while a draft is open or not yet copied. Sending or discarding here removes the copy. Turning this off pauses it; nothing is deleted.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Signatures") {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading) {
                        List(selection: $selected) {
                            ForEach(outgoing.signatures) { s in Text(s.name).tag(s.id) }
                        }
                        .frame(width: 170, height: 170)
                        HStack {
                            Button {
                                let s = Signature(name: "New signature", text: "")
                                outgoing.signatures.append(s)
                                selected = s.id
                            } label: { Image(systemName: "plus") }
                            Button {
                                if let id = selected {
                                    outgoing.signatures.removeAll { $0.id == id }
                                    outgoing.defaultSignature = outgoing.defaultSignature.filter { $0.value != id }
                                    selected = nil
                                }
                            } label: { Image(systemName: "minus") }
                            .disabled(selected == nil)
                        }
                        .buttonStyle(.borderless)
                    }
                    if let i = outgoing.signatures.firstIndex(where: { $0.id == selected }) {
                        VStack(alignment: .leading, spacing: 6) {
                            TextField("Name", text: $outgoing.signatures[i].name)
                            TextEditor(text: $outgoing.signatures[i].text)
                                .font(.body)
                                .frame(height: 140)
                                .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                        }
                    } else {
                        Text(outgoing.signatures.isEmpty ? "Click + to write your first signature." : "Select a signature to edit it.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 170)
                    }
                }
            }

            Section("Default signature for each account") {
                ForEach(model.accounts) { a in
                    Picker(a.email, selection: Binding(
                        get: { outgoing.defaultSignature[a.email] },
                        set: { outgoing.defaultSignature[a.email] = $0 })) {
                        Text("None").tag(String?.none)
                        ForEach(outgoing.signatures) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
                Text("New messages and replies start with this signature. You can switch it in any compose window.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Delay sending") {
                Picker("Hold each message for", selection: Binding(
                    get: { SendDelay(rawValue: outgoing.delaySeconds) ?? .off },
                    set: { outgoing.delaySeconds = $0.rawValue })) {
                    ForEach(SendDelay.allCases) { Text($0.label).tag($0) }
                }
                Text("Gives you time to Undo after clicking Send. Each compose window also has “Send Later…” for a specific date and time.")
                    .font(.caption).foregroundStyle(.secondary)
                Label("Delayed and scheduled messages only go out while your Mac is on and Pilot Mail is running. If it isn't, they're sent the next time Pilot Mail opens.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
        .formStyle(.grouped)
    }
}
