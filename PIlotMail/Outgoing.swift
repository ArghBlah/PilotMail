import Foundation
import SwiftUI

/// Signatures and the outbox (delayed / scheduled sending).
/// Uses shared types from OutgoingCore.swift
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
    var outbox: [AnyScheduledSend] = []
    /// The message just queued with the global delay, for the "Sending in… Undo" bar.
    var justQueued: AnyScheduledSend?
    /// Attachments to hand back to a compose window reopened by Undo/Edit.
    var returnedAttachments: [UUID: [MIME.OutgoingAttachment]] = [:]

    private weak var model: AppModel?
    private var loopStarted = false
    private var loopTask: Task<Void, Never>?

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
        outbox = files.compactMap { try? JSONDecoder().decode(AnyScheduledSend.self, from: Data(contentsOf: $0)) }
            .sorted { $0.sendAt < $1.sendAt }
        // (8.5) Sleeps until the next email is due (or a minute, if the Outbox is empty), instead of
        // waking every 3 seconds all day. Queuing or Send Now wakes it straight away.
        loopTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                await self?.sendDue()
                let next = self?.outbox.filter { !$0.permanentFailure }.map(\.sendAt).min()
                let wait = next.map { min(max($0.timeIntervalSinceNow, 0.5), 60) } ?? 60
                let nap = Task { _ = try? await Task.sleep(for: .seconds(wait), tolerance: .seconds(next == nil ? 10 : 0.5)) }
                self?.napping = nap
                await nap.value
            }
        }
    }

    /// Stops the outbox processing loop. Called when the app terminates.
    func stop() {
        loopTask?.cancel()
        loopTask = nil
        loopStarted = false
    }

    func queue(_ item: AnyScheduledSend, showUndo: Bool) {
        outbox.append(item)
        outbox.sort { $0.sendAt < $1.sendAt }
        persist(item)
        if showUndo { justQueued = item }
        napping?.cancel()          // (8.5) wake the Outbox so it knows when this one is due
    }

    /// Takes a message out of the outbox (for Undo / Edit). Returns it so its draft can be reopened.
    @discardableResult
    func cancel(_ id: String) -> AnyScheduledSend? {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return nil }
        let item = outbox.remove(at: i)
        try? FileManager.default.removeItem(at: Outgoing.folder.appendingPathComponent("\(id).json"))
        if justQueued?.id == id { justQueued = nil }
        if let draft = try? item.decodeDraft(as: ComposeDraft.self) {
            returnedAttachments[draft.id] = item.attachments
        }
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
        let due = outbox.filter { !$0.permanentFailure && $0.sendAt <= Date() }
        for item in due {
            guard let svc = model.mail(item.account) else { continue }
            do {
                try await svc.send(raw: item.raw, threadID: item.threadID)
                outbox.removeAll { $0.id == item.id }
                try? FileManager.default.removeItem(at: Outgoing.folder.appendingPathComponent("\(item.id).json"))
                if justQueued?.id == item.id { justQueued = nil }
                if let draft = try? item.decodeDraft(as: ComposeDraft.self) {
                    model.noteSent(draft, threadID: item.threadID)      // (8.3) contacts and Waiting On, now it has gone
                }
                if let key = item.archiveThread { await model.archiveAfterSending(key) }     // (7.8)
                if let t = item.threadID {
                    let key = "\(item.account)|\(t)"
                    model.messageCache[key] = nil
                    MessageCache.remove(key)
                }
            } catch {
                // Classify error: retryable (network, rate limit) vs permanent (auth, not found, invalid)
                let isRetryable = isRetryableError(error)
                if isRetryable {
                    // Try again with exponential backoff (max 1 hour)
                    if let i = outbox.firstIndex(where: { $0.id == item.id }) {
                        let attempt = outbox[i].retryCount + 1
                        outbox[i].retryCount = attempt
                        outbox[i].lastError = error.localizedDescription
                        let delay = min(60 * pow(2.0, Double(attempt - 1)), 3600)  // 1m, 2m, 4m, 8m... max 1h
                        outbox[i].sendAt = Date().addingTimeInterval(delay)
                        persist(outbox[i])
                        ProblemLog.shared.note("Sending", "\"\(item.subject)\" to \(item.to): \(error.localizedDescription). Retry \(attempt) in \(Int(delay/60))m.")      // (8.1)
                    }
                } else {
                    // Permanent error: stop retrying, surface to user
                    if let i = outbox.firstIndex(where: { $0.id == item.id }) {
                        outbox[i].lastError = error.localizedDescription
                        outbox[i].permanentFailure = true
                        persist(outbox[i])
                        ProblemLog.shared.note("Sending", "PERMANENT FAILURE: \"\(item.subject)\" to \(item.to): \(error.localizedDescription). Will not retry.")      // (8.1)
                        model.errorMessage = "Failed to send \"\(item.subject)\" to \(item.to): \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    /// Determines if an error is retryable (transient) or permanent.
    /// Retryable: network errors, timeouts, rate limits (429), server errors (5xx)
    /// Permanent: auth failures (401/403), not found (404), invalid request (400), quota exceeded
    private func isRetryableError(_ error: Error) -> Bool {
        let nsError = error as NSError
        // Check for common network error codes
        if nsError.domain == NSURLErrorDomain {
            let retryableCodes: Set<Int> = [
                NSURLErrorTimedOut,
                NSURLErrorCannotConnectToHost,
                NSURLErrorNetworkConnectionLost,
                NSURLErrorNotConnectedToInternet,
                NSURLErrorDNSLookupFailed,
                NSURLErrorResourceUnavailable,
                NSURLErrorServerCertificateUntrusted,
                NSURLErrorServerCertificateHasBadDate,
                NSURLErrorServerCertificateNotYetValid,
                NSURLErrorSecureConnectionFailed
            ]
            if retryableCodes.contains(nsError.code) { return true }
        }
        // Check HTTP status codes if available
        if let httpResponse = nsError.userInfo["HTTPResponse"] as? HTTPURLResponse {
            let status = httpResponse.statusCode
            // Retryable: 429 (rate limit), 5xx (server errors)
            // Permanent: 400 (bad request), 401 (unauthorized), 403 (forbidden), 404 (not found), 410 (gone)
            if status == 429 || (500...599).contains(status) { return true }
            if (400...499).contains(status) && status != 429 { return false }
        }
        // Check error description for common permanent error patterns
        let desc = error.localizedDescription.lowercased()
        let permanentPatterns = [
            "authentication failed", "invalid credentials", "unauthorized", "forbidden",
            "not found", "does not exist", "account not found", "deleted",
            "quota exceeded", "limit exceeded", "invalid request", "bad request"
        ]
        for pattern in permanentPatterns {
            if desc.contains(pattern) { return false }
        }
        // Default to retryable for unknown errors
        return true
    }

    private var sendingRound = false      // (8.3)
    private var napping: Task<Void, Never>?      // (8.5) the Outbox's sleep between rounds

    private func persist(_ item: AnyScheduledSend) {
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
                        if let item = outgoing.cancel(q.id),
                           let draft = try? item.decodeDraft(as: ComposeDraft.self) {
                            openWindow(value: draft)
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
}

struct OutboxButton: View {
    @Environment(\.openWindow) private var openWindow
    let outgoing = Outgoing.shared
    @State private var open = false

    var body: some View {
        Button { open.toggle() } label: {
            Label(outgoing.outbox.isEmpty ? "Outbox" : "Outbox (\(outgoing.outbox.count))", systemImage: "tray.and.arrow.up")
        }
        .help("Messages waiting to be sent")
        .popover(isPresented: $open) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Outbox").font(.headline)
                if outgoing.outbox.isEmpty {
                    Text("No messages waiting to be sent.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Sends only while your Mac is on and Pilot Mail is running. Anything missed goes out as soon as Pilot Mail opens.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(outgoing.outbox) { item in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.subject.isEmpty ? "(no subject)" : item.subject).lineLimit(1)
                                Text("To \(item.to) · \(item.sendAt.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                if let e = item.lastError {
                                    Text(item.permanentFailure ? "Failed permanently: \(e)" : "Didn't send yet: \(e). Trying again shortly.")
                                        .font(.caption2).foregroundStyle(item.permanentFailure ? .red : .orange)
                                }
                            }
                            Spacer()
                            if !item.permanentFailure {
                                Button("Send now") { outgoing.sendNow(item.id) }.controlSize(.small)
                            }
                            Button("Edit") {
                                if let i = outgoing.cancel(item.id),
                                   let draft = try? i.decodeDraft(as: ComposeDraft.self) {
                                    openWindow(value: draft)
                                    open = false
                                }
                            }
                            .controlSize(.small)
                            if item.permanentFailure {
                                Button("Discard", role: .destructive) { _ = outgoing.cancel(item.id) }
                                    .controlSize(.small)
                            }
                        }
                    }
                }
            }
            .padding()
            .frame(width: 440)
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

            // PGP / GPG Encryption & Signing
            Section("Encryption & Signing (PGP/GPG)") {
                PGPKeyManagementView()
            }
        }
        .formStyle(.grouped)
    }
}

/// PGP Key Management View for Settings
struct PGPKeyManagementView: View {
    @Environment(AppModel.self) private var model
    @State private var pgpManager = PGPManager.shared
    @State private var showImport = false
    @State private var showGenerate = false
    @State private var selectedKey: PGPKey?
    @State private var importText = ""
    @State private var importIsPrivate = false
    @State private var generateName = ""
    @State private var generateEmail = ""
    @State private var generatePassphrase = ""
    @State private var generateAlgorithm = "ed25519"
    @State private var errorMessage: String?
    @State private var showError = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Toolbar
            if let reason = pgpManager.unavailableReason {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack {
                Button("Import Key…") { showImport = true }
                    .disabled(!pgpManager.isAvailable)
                Button("Generate Key…") { showGenerate = true }
                    .disabled(!pgpManager.isAvailable)
                Spacer()
                Text("\(pgpManager.privateKeys.count) private, \(pgpManager.publicKeys.count) public")
                    .font(.caption).foregroundStyle(.secondary)
            }

            if pgpManager.keys.isEmpty {
                Text("No PGP keys yet. Import a key or generate a new pair to start signing and encrypting emails.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                List(selection: $selectedKey) {
                    Section("Private Keys (for signing & decrypting)") {
                        ForEach(pgpManager.privateKeys) { key in
                            PGPKeyRow(key: key, isPrivate: true, onDelete: { deleteKey(key) })
                                .tag(key)
                        }
                    }
                    Section("Public Keys (for verifying & encrypting)") {
                        ForEach(pgpManager.publicKeys) { key in
                            PGPKeyRow(key: key, isPrivate: false, onDelete: { deleteKey(key) })
                                .tag(key)
                        }
                    }
                }
                .frame(height: 300)

                if let key = selectedKey {
                    PGPKeyDetailView(key: key)
                }
            }
        }
        .sheet(isPresented: $showImport) {
            PGPImportSheet(
                text: $importText,
                isPrivate: $importIsPrivate,
                onImport: { await importKey() }
            )
        }
        .sheet(isPresented: $showGenerate) {
            PGPGenerateSheet(
                name: $generateName,
                email: $generateEmail,
                passphrase: $generatePassphrase,
                algorithm: $generateAlgorithm,
                onGenerate: { await generateKey() }
            )
        }
        .alert("Error", isPresented: $showError, presenting: errorMessage) { _ in
            Button("OK") { errorMessage = nil }
        } message: { msg in Text(msg) }
    }

    private func importKey() async {
        do {
            _ = try await pgpManager.importKey(armored: importText, isPrivate: importIsPrivate)
            importText = ""
            importIsPrivate = false
            showImport = false
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    private func generateKey() async {
        guard !generateName.trimmingCharacters(in: .whitespaces).isEmpty,
              !generateEmail.trimmingCharacters(in: .whitespaces).isEmpty,
              !generatePassphrase.isEmpty else {
            errorMessage = "Please fill in all fields"
            showError = true
            return
        }
        do {
            _ = try await pgpManager.generateKey(
                name: generateName.trimmingCharacters(in: .whitespaces),
                email: generateEmail.trimmingCharacters(in: .whitespaces),
                passphrase: generatePassphrase,
                algorithm: generateAlgorithm
            )
            generateName = ""
            generateEmail = ""
            generatePassphrase = ""
            showGenerate = false
        } catch {
            errorMessage = error.localizedDescription
            showError = true
        }
    }

    private func deleteKey(_ key: PGPKey) {
        Task {
            do {
                try await pgpManager.deleteKey(fingerprint: key.fingerprint, isPrivate: key.isPrivate)
            } catch {
                errorMessage = error.localizedDescription
                showError = true
            }
        }
    }
}

/// A single key row in the list
struct PGPKeyRow: View {
    let key: PGPKey
    let isPrivate: Bool
    let onDelete: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(key.displayName)
                    .font(.system(.body, design: .monospaced))
                Text(key.userIDs.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Label(key.algorithm, systemImage: key.isPrivate ? "key.fill" : "key")
                        .font(.caption2)
                    if let expires = key.expires {
                        Label(expires.formatted(date: .abbreviated, time: .omitted), systemImage: "calendar")
                            .font(.caption2)
                    } else {
                        Label("No expiry", systemImage: "infinity")
                            .font(.caption2)
                    }
                    if key.canSign { Label("Sign", systemImage: "signature").font(.caption2) }
                    if key.canEncrypt { Label("Encrypt", systemImage: "lock").font(.caption2) }
                    if key.isRevoked { Label("REVOKED", systemImage: "exclamationmark.triangle").font(.caption2).foregroundStyle(.red) }
                }
            }
            Spacer()
            Menu {
                Button("Delete", role: .destructive, action: onDelete)
                if isPrivate {
                    Button("Export Private Key…") { /* TODO: export with passphrase */ }
                }
                Button("Export Public Key") { /* TODO: copy to clipboard */ }
                Menu("Trust: \(key.trust.label)") {
                    ForEach(TrustLevel.allCases) { level in
                        Button(level.label) {
                            // TODO: update trust
                        }.disabled(key.trust == level)
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .foregroundStyle(.secondary)
            }
            .menuStyle(.borderlessButton)
        }
        .padding(.vertical, 4)
    }
}

/// Detailed view of a selected key
struct PGPKeyDetailView: View {
    let key: PGPKey

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Key Details").font(.headline)
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 6) {
                GridRow { Text("Fingerprint:"); Text(key.fingerprint).font(.system(.caption, design: .monospaced)).textSelection(.enabled) }
                GridRow { Text("Key ID:"); Text(key.keyID).font(.system(.caption, design: .monospaced)) }
                GridRow { Text("Algorithm:"); Text("\(key.algorithm) (\(key.keySize) bits)") }
                GridRow { Text("Created:"); Text(key.created.formatted(date: .abbreviated, time: .shortened)) }
                if let expires = key.expires {
                    GridRow { Text("Expires:"); Text(expires.formatted(date: .abbreviated, time: .shortened)) }
                }
                GridRow { Text("Capabilities:"); Text(capabilitiesString).foregroundStyle(.secondary) }
                GridRow { Text("Trust:"); Text(key.trust.label) }
                GridRow { Text("Status:"); Text(key.isRevoked ? "Revoked" : "Valid").foregroundStyle(key.isRevoked ? .red : .green) }
                GridRow { Text("Emails:"); Text(key.userIDs.map { MIME.address($0) }.joined(separator: ", ")).foregroundStyle(.secondary) }
            }
            .font(.caption)

            if key.isPrivate {
                Divider()
                Text("This private key can be used to sign outgoing emails and decrypt incoming ones.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private var capabilitiesString: String {
        var caps: [String] = []
        if key.canSign { caps.append("Sign") }
        if key.canEncrypt { caps.append("Encrypt") }
        if key.canCertify { caps.append("Certify") }
        return caps.isEmpty ? "None" : caps.joined(separator: ", ")
    }
}

/// Sheet for importing a PGP key
struct PGPImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var text: String
    @Binding var isPrivate: Bool
    let onImport: () async -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Paste an armored (ASCII) PGP key") {
                    TextEditor(text: $text)
                        .font(.system(.body, design: .monospaced))
                        .frame(minHeight: 200)
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))
                    Toggle("This is a private key", isOn: $isPrivate)
                }
                Section {
                    Text("Paste the entire armored key block, including the ----BEGIN PGP ...---- and ----END PGP ...---- lines. Private keys let you sign and decrypt; public keys let you verify and encrypt to others.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .padding()
            .frame(width: 500, height: 400)
            .navigationTitle("Import PGP Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Import") { Task { await onImport(); dismiss() } }.disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

/// Sheet for generating a new PGP key pair
struct PGPGenerateSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var name: String
    @Binding var email: String
    @Binding var passphrase: String
    @Binding var algorithm: String
    let onGenerate: () async -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Your identity") {
                    TextField("Name", text: $name)
                    TextField("Email", text: $email)
                        .textContentType(.emailAddress)
                }
                Section("Passphrase") {
                    SecureField("Passphrase (protects your private key)", text: $passphrase)
                    Text("Choose a strong passphrase. You'll need it to sign and decrypt.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Algorithm") {
                    Picker("Type", selection: $algorithm) {
                        Text("Ed25519 (modern, recommended)").tag("ed25519")
                        Text("RSA 4096 (wide compatibility)").tag("rsa4096")
                        Text("RSA 3072").tag("rsa3072")
                        Text("ECC NIST P-256").tag("nistp256")
                    }
                    Text("Ed25519 keys are smaller, faster, and more secure. RSA is compatible with older systems.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .padding()
            .frame(width: 500, height: 450)
            .navigationTitle("Generate PGP Key")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Generate") { Task { await onGenerate(); dismiss() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty ||
                                  email.trimmingCharacters(in: .whitespaces).isEmpty ||
                                  passphrase.isEmpty)
                }
            }
        }
    }
}
