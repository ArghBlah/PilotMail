import Foundation
import SwiftUI
import UIKit

/// iOS implementation of signatures, delayed sending, and Send Later (backed by OutgoingCore).
@MainActor
@Observable
final class PhoneOutgoing {
    static let shared = PhoneOutgoing()
    static let sendArchiveKey = "sendArchive"

    // MARK: Signatures

    var signatures: [Signature] = PhoneOutgoing.loadJSON("signatures") ?? [] {
        didSet { PhoneOutgoing.saveJSON(signatures, "signatures") }
    }
    var defaultSignature: [String: String] = PhoneOutgoing.loadJSON("defaultSignature") ?? [:] {
        didSet { PhoneOutgoing.saveJSON(defaultSignature, "defaultSignature") }
    }

    func signature(_ id: String?) -> Signature? { signatures.first { $0.id == id } }
    func defaultSignatureID(for account: String) -> String? {
        guard let id = defaultSignature[account], signature(id) != nil else { return nil }
        return id
    }

    // MARK: Delayed sending & Outbox

    var delaySeconds: Int = {
        let d = UserDefaults.standard
        if d.object(forKey: "sendDelay") != nil { return d.integer(forKey: "sendDelay") }
        // One-time fallback from legacy phoneUndoSendSeconds
        if d.object(forKey: PhoneModel.undoSendKey) != nil { return d.integer(forKey: PhoneModel.undoSendKey) }
        return 10
    }() {
        didSet { UserDefaults.standard.set(delaySeconds, forKey: "sendDelay") }
    }

    var outbox: [AnyScheduledSend] = []
    var justQueued: AnyScheduledSend?
    var returnedAttachments: [UUID: [MIME.OutgoingAttachment]] = [:]

    private weak var model: PhoneModel?
    private var loopStarted = false
    private var sendingRound = false
    private var napping: Task<Void, Never>?
    private var loopTask: Task<Void, Never>?

    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Outbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// Loads the outbox, migrates any legacy single iPhone signature once, and starts the foreground loop.
    func start(model: PhoneModel) {
        self.model = model
        guard !loopStarted else { return }
        loopStarted = true

        migrateLegacySignatureIfNeeded(accounts: model.accounts)

        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        outbox = files.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let item = try? JSONDecoder().decode(AnyScheduledSend.self, from: data) else { return nil }
            return item
        }.sorted { $0.sendAt < $1.sendAt }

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

    private func migrateLegacySignatureIfNeeded(accounts: [Account]) {
        let d = UserDefaults.standard
        guard !d.bool(forKey: "phoneSignatureMigrated") else { return }
        d.set(true, forKey: "phoneSignatureMigrated")
        let legacy = d.string(forKey: PhoneModel.signatureKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !legacy.isEmpty, signatures.isEmpty else { return }
        let sig = Signature(name: "iPhone", text: legacy)
        signatures.append(sig)
        for a in accounts { defaultSignature[a.email] = sig.id }
    }

    /// Wakes the outbox loop when returning to the foreground.
    func wake() {
        napping?.cancel()
    }

    /// Sends any immediately-due or Undo-waiting messages before iOS suspends the app.
    func flushOnBackground() {
        // Flush any short-delay Undo item immediately so it doesn't stall until next launch
        if let q = justQueued, q.sendAt.timeIntervalSinceNow <= Double(max(delaySeconds, 30) + 5) {
            sendNow(q.id)
        }
        guard outbox.contains(where: { !$0.permanentFailure && $0.sendAt <= Date() }) else { return }
        let ticket = BackgroundTicket()
        ticket.id = UIApplication.shared.beginBackgroundTask(withName: "SendOutbox") {
            MainActor.assumeIsolated { ticket.end() }
        }
        Task { @MainActor [weak self] in
            await self?.sendDue()
            ticket.end()
        }
    }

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
        napping?.cancel()
    }

    @discardableResult
    func cancel(_ id: String) -> AnyScheduledSend? {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return nil }
        let item = outbox.remove(at: i)
        try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(id).json"))
        if justQueued?.id == id { justQueued = nil }
        if let draft = try? item.decodeDraft(as: PhoneDraft.self) {
            returnedAttachments[draft.id] = item.attachments
        }
        return item
    }

    func sendNow(_ id: String) {
        guard let i = outbox.firstIndex(where: { $0.id == id }) else { return }
        outbox[i].permanentFailure = false
        outbox[i].sendAt = Date()
        napping?.cancel()
    }

    private func sendDue() async {
        guard let model else { return }
        guard !sendingRound else { return }
        sendingRound = true
        defer { sendingRound = false }

        let due = outbox.filter { !$0.permanentFailure && $0.sendAt <= Date() }
        for item in due {
            guard let svc = model.mail(item.account) else { continue }
            do {
                try await svc.send(raw: item.raw, threadID: item.threadID)

                outbox.removeAll { $0.id == item.id }
                try? FileManager.default.removeItem(at: Self.folder.appendingPathComponent("\(item.id).json"))
                if justQueued?.id == item.id { justQueued = nil }

                if let draft = try? item.decodeDraft(as: PhoneDraft.self) {
                    model.noteSent(draft, threadID: item.threadID)
                }
                if let key = item.archiveThread {
                    await model.archiveAfterSending(key)
                }
            } catch {
                guard let i = outbox.firstIndex(where: { $0.id == item.id }) else { continue }
                if isRetryableError(error) {
                    let attempt = outbox[i].retryCount + 1
                    outbox[i].retryCount = attempt
                    outbox[i].lastError = error.localizedDescription
                    let delay = min(60 * pow(2.0, Double(attempt - 1)), 3600)
                    outbox[i].sendAt = Date().addingTimeInterval(delay)
                    persist(outbox[i])
                    model.problem = "Sending “\(item.subject)” failed: \(error.localizedDescription). Retrying in \(Int(delay / 60))m."
                } else {
                    outbox[i].lastError = error.localizedDescription
                    outbox[i].permanentFailure = true
                    persist(outbox[i])
                    if justQueued?.id == item.id { justQueued = nil }
                    model.problem = "Couldn't send “\(item.subject)”: \(error.localizedDescription). Open Outbox to edit or discard."
                }
            }
        }
    }

    private func isRetryableError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            let retryable: Set<Int> = [
                NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost,
                NSURLErrorNotConnectedToInternet, NSURLErrorDNSLookupFailed, NSURLErrorResourceUnavailable,
                NSURLErrorSecureConnectionFailed
            ]
            if retryable.contains(nsError.code) { return true }
        }
        let desc = error.localizedDescription.lowercased()
        let permanent = ["authentication failed", "invalid credentials", "unauthorized", "forbidden",
                         "not found", "does not exist", "quota exceeded", "invalid request", "bad request"]
        return !permanent.contains(where: desc.contains)
    }

    private func persist(_ item: AnyScheduledSend) {
        if let data = try? JSONEncoder().encode(item) {
            try? data.write(to: Self.folder.appendingPathComponent("\(item.id).json"), options: [.atomic, .completeFileProtection])
        }
    }

    private static func loadJSON<T: Decodable>(_ key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private static func saveJSON<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { UserDefaults.standard.set(data, forKey: key) }
    }
}

// MARK: - iOS UI Components

/// The "Sending in 10s · Undo" bar for iOS.
struct PhoneOutboxBar: View {
    @Environment(PhoneModel.self) private var model
    let outgoing = PhoneOutgoing.shared

    var body: some View {
        if let q = outgoing.justQueued {
            TimelineView(.periodic(from: .now, by: 1)) { tl in
                let left = max(0, Int(q.sendAt.timeIntervalSince(tl.date)))
                HStack(spacing: 8) {
                    Image(systemName: "paperplane").foregroundStyle(Color.accentColor)
                    Text("Sending “\(q.subject.isEmpty ? "(no subject)" : q.subject)” in \(left)s")
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("Now") { outgoing.sendNow(q.id) }
                    Button("Undo") {
                        if let item = outgoing.cancel(q.id),
                           let draft = try? item.decodeDraft(as: PhoneDraft.self) {
                            model.compose(draft)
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
}

/// Outbox button for iOS toolbar, opening a native sheet.
struct PhoneOutboxButton: View {
    @Environment(PhoneModel.self) private var model
    let outgoing = PhoneOutgoing.shared
    @State private var open = false

    var body: some View {
        if !outgoing.outbox.isEmpty {
            Button { open = true } label: {
                Image(systemName: "tray.and.arrow.up")
            }
            .accessibilityLabel("Outbox (\(outgoing.outbox.count))")
            .sheet(isPresented: $open) {
                NavigationStack {
                    List {
                        Section {
                            Text("Scheduled messages send while Pilot Mail is open. Any missed sends go out the next time you open the app.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Section("Waiting (\(outgoing.outbox.count))") {
                            ForEach(outgoing.outbox) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.subject.isEmpty ? "(no subject)" : item.subject)
                                        .font(.subheadline.weight(.medium))
                                        .lineLimit(1)
                                    Text("To \(item.to) · \(item.sendAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                    if let e = item.lastError {
                                        Text(item.permanentFailure ? "Failed: \(e)" : "Retrying soon: \(e)")
                                            .font(.caption2)
                                            .foregroundStyle(item.permanentFailure ? .red : .orange)
                                    }
                                }
                                .swipeActions(edge: .trailing) {
                                    Button("Discard", role: .destructive) { _ = outgoing.cancel(item.id) }
                                    Button("Edit") {
                                        if let item = outgoing.cancel(item.id),
                                           let draft = try? item.decodeDraft(as: PhoneDraft.self) {
                                            open = false
                                            model.compose(draft)
                                        }
                                    }.tint(.gray)
                                    if !item.permanentFailure {
                                        Button("Send now") { outgoing.sendNow(item.id) }.tint(.blue)
                                    }
                                }
                            }
                        }
                    }
                    .navigationTitle("Outbox")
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

/// Native iOS Settings → Compose & Signatures screen.
struct PhoneComposeSettings: View {
    @Environment(PhoneModel.self) private var model
    @Bindable var outgoing = PhoneOutgoing.shared
    @AppStorage(PhoneOutgoing.sendArchiveKey) private var sendArchive = false
    @AppStorage(TemplatesStore.myNameKey) private var myName = ""

    var body: some View {
        Form {
            Section {
                Picker("Hold each message for", selection: Binding(
                    get: { SendDelay(rawValue: outgoing.delaySeconds) ?? .s10 },
                    set: { outgoing.delaySeconds = $0.rawValue }
                )) {
                    ForEach(SendDelay.allCases) { Text($0.label).tag($0) }
                }
            } header: {
                Text("Undo Send & Delay")
            } footer: {
                Text("Waits this long before sending so you can tap Undo. For a specific date and time, tap the clock icon in Compose.")
            }

            Section {
                Toggle("Make Send & Archive the default on replies", isOn: $sendArchive)
            } header: {
                Text("Replies")
            } footer: {
                Text("Sends your reply and archives the conversation out of your Inbox in one step. With Undo Send on, archiving happens once the email actually sends.")
            }

            Section {
                ForEach($outgoing.signatures) { $sig in
                    NavigationLink {
                        PhoneSignatureEditor(signature: $sig)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sig.name.isEmpty ? "Untitled" : sig.name)
                            if !sig.text.isEmpty {
                                Text(sig.text).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    let removed = offsets.map { outgoing.signatures[$0].id }
                    outgoing.signatures.remove(atOffsets: offsets)
                    outgoing.defaultSignature = outgoing.defaultSignature.filter { !removed.contains($0.value) }
                }
                Button {
                    outgoing.signatures.append(Signature(name: "New signature", text: ""))
                } label: {
                    Label("Add Signature", systemImage: "plus.circle")
                }
            } header: {
                Text("Signatures")
            } footer: {
                Text("Swipe left to delete a signature. Tap one to edit its name and text.")
            }

            if !outgoing.signatures.isEmpty && !model.accounts.isEmpty {
                Section("Default signature per account") {
                    ForEach(model.accounts) { a in
                        Picker(a.email, selection: Binding(
                            get: { outgoing.defaultSignature[a.email] },
                            set: { outgoing.defaultSignature[a.email] = $0 }
                        )) {
                            Text("None").tag(String?.none)
                            ForEach(outgoing.signatures) { s in
                                Text(s.name.isEmpty ? "Untitled" : s.name).tag(Optional(s.id))
                            }
                        }
                    }
                }
            }

            Section {
                TextField("Your name (for {my name} in templates)", text: $myName)
                NavigationLink("Manage Templates (\(TemplatesStore.shared.all.count))") {
                    PhoneTemplatesSettings()
                }
            } header: {
                Text("Templates")
            }
        }
        .navigationTitle("Compose")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct PhoneSignatureEditor: View {
    @Binding var signature: Signature

    var body: some View {
        Form {
            Section("Name") {
                TextField("Signature name", text: $signature.name)
            }
            Section("Text") {
                TextEditor(text: $signature.text)
                    .frame(minHeight: 140)
            }
        }
        .navigationTitle(signature.name.isEmpty ? "Signature" : signature.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct PhoneTemplatesSettings: View {
    @State private var store = TemplatesStore.shared
    @State private var adding = false
    @State private var newName = ""
    @State private var newSubject = ""
    @State private var newBody = ""

    var body: some View {
        List {
            ForEach(store.all) { t in
                VStack(alignment: .leading, spacing: 3) {
                    Text(t.name.isEmpty ? "Untitled" : t.name).font(.headline)
                    if !t.subject.isEmpty {
                        Text(t.subject).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(t.body).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                .padding(.vertical, 2)
            }
            .onDelete { offsets in
                for i in offsets { store.remove(id: store.all[i].id) }
            }
        }
        .navigationTitle("Templates")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { adding = true } label: { Image(systemName: "plus") }
            }
        }
        .sheet(isPresented: $adding) {
            NavigationStack {
                Form {
                    TextField("Template name", text: $newName)
                    TextField("Subject (optional)", text: $newSubject)
                    Section("Body") {
                        TextEditor(text: $newBody).frame(minHeight: 140)
                    }
                    Section {
                        Text("Placeholders: {first name}, {name}, {my name}, {date}, {day}, {tomorrow}")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .navigationTitle("New Template")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { adding = false } }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Save") {
                            store.add(MailTemplate(name: newName.isEmpty ? "Template" : newName, subject: newSubject, body: newBody))
                            newName = ""; newSubject = ""; newBody = ""
                            adding = false
                        }
                        .disabled(newBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}
