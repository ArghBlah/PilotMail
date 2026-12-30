import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - Writing (iPhone 2.0)
//
// New messages, Reply, Reply All and Forward (attachments come along). Add photos or files.
// Suggestions as you type a name or address: people you've written to from this iPhone, then people in your Inbox.
// Cancel asks whether to keep a draft. Sent messages wait a few seconds so you can undo them.

/// Which kind of answer to an email.
enum ReplyKind { case reply, replyAll, forward }

/// A message being written. Kept on the iPhone while it's a draft.
struct PhoneDraft: Codable, Identifiable, Hashable {
    var id = UUID()
    var from: String
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""
    /// The email you're replying to or forwarding, added below your signature.
    var quote = ""
    var includeQuote = true
    /// (4.5) The same earlier email with its formatting, sent as HTML. nil (older drafts) = the plain `quote`.
    var quoteHTML: String?
    var inReplyTo: String?
    var references: String?
    var threadID: String?
    var threadAccount: String?                // replies only stay in the conversation from the same account
    var attachments: [MIME.OutgoingAttachment] = []
    var savedAt = Date()
    /// The copy in the account's Drafts folder (so your Mac sees it).
    var serverDraftID: String?
    /// Why it couldn't be sent, if it couldn't.
    var failed: String?
    /// Markdown composition (stored as plain text in body, rendered to HTML for sending)
    var useMarkdown: Bool = false
    /// Chosen signature ID (nil = account's default signature).
    var signatureID: String? = nil
    /// Track this message in Waiting On once sent.
    var trackReply: Bool = false

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        from = try c.decode(String.self, forKey: .from)
        to = try c.decodeIfPresent(String.self, forKey: .to) ?? ""
        cc = try c.decodeIfPresent(String.self, forKey: .cc) ?? ""
        bcc = try c.decodeIfPresent(String.self, forKey: .bcc) ?? ""
        subject = try c.decodeIfPresent(String.self, forKey: .subject) ?? ""
        body = try c.decodeIfPresent(String.self, forKey: .body) ?? ""
        quote = try c.decodeIfPresent(String.self, forKey: .quote) ?? ""
        includeQuote = try c.decodeIfPresent(Bool.self, forKey: .includeQuote) ?? true
        quoteHTML = try c.decodeIfPresent(String.self, forKey: .quoteHTML)
        inReplyTo = try c.decodeIfPresent(String.self, forKey: .inReplyTo)
        references = try c.decodeIfPresent(String.self, forKey: .references)
        threadID = try c.decodeIfPresent(String.self, forKey: .threadID)
        threadAccount = try c.decodeIfPresent(String.self, forKey: .threadAccount)
        attachments = try c.decodeIfPresent([MIME.OutgoingAttachment].self, forKey: .attachments) ?? []
        savedAt = try c.decodeIfPresent(Date.self, forKey: .savedAt) ?? Date()
        serverDraftID = try c.decodeIfPresent(String.self, forKey: .serverDraftID)
        failed = try c.decodeIfPresent(String.self, forKey: .failed)
        useMarkdown = try c.decodeIfPresent(Bool.self, forKey: .useMarkdown) ?? false
        signatureID = try c.decodeIfPresent(String.self, forKey: .signatureID)
        trackReply = try c.decodeIfPresent(Bool.self, forKey: .trackReply) ?? false
    }

    init(from: String) { self.from = from }

    var hasRecipients: Bool {
        ![to, cc, bcc].allSatisfy { $0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    var attachmentBytes: Int { attachments.reduce(0) { $0 + $1.data.count } }

    // MARK: Reply and forward

    static func reply(to m: MailMessage, all: Bool, me: String, myAccounts: Set<String> = []) -> PhoneDraft {
        var d = PhoneDraft(from: me)
        let mine = Set(myAccounts.map { $0.lowercased() }).union([me.lowercased()])
        let wroteIt = mine.contains(MIME.address(m.from).lowercased())
        if wroteIt {
            // Replying to a message you sent (reply or forward): address the original recipients, never yourself.
            var seen = mine
            var origTo: [String] = []
            for p in splitAddresses(m.to) {
                let a = MIME.address(p).lowercased()
                guard !a.isEmpty, seen.insert(a).inserted else { continue }
                origTo.append(p)
            }
            d.to = origTo.isEmpty ? m.to : origTo.joined(separator: ", ")
            if all {
                var others: [String] = []
                for p in splitAddresses(m.cc) {
                    let a = MIME.address(p).lowercased()
                    guard !a.isEmpty, seen.insert(a).inserted else { continue }
                    others.append(p)
                }
                d.cc = others.joined(separator: ", ")
            }
        } else {
            let primary = m.replyTo.isEmpty ? m.from : m.replyTo
            d.to = primary
            if all {
                var seen = mine
                for p in splitAddresses(primary) { seen.insert(MIME.address(p).lowercased()) }
                var others: [String] = []
                for p in splitAddresses(m.to + "," + m.cc) {
                    let a = MIME.address(p).lowercased()
                    guard !a.isEmpty, seen.insert(a).inserted else { continue }
                    others.append(p)
                }
                d.cc = others.joined(separator: ", ")
            }
        }
        d.subject = m.subject.lowercased().hasPrefix("re:") ? m.subject : "Re: \(m.subject)"
        let text = MIME.plainText(m.html)
        let quoted = text.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        d.quote = "On \(m.date.formatted(date: .abbreviated, time: .shortened)), \(m.fromName) wrote:\n\(quoted)"
        d.quoteHTML = PhoneQuote.replyHTML(intro: "On \(m.date.formatted(date: .abbreviated, time: .shortened)), \(m.fromName) wrote:", html: m.html)      // (4.5)
        d.inReplyTo = m.messageIDHeader
        d.references = m.references
        d.threadID = m.threadID
        d.threadAccount = m.account
        return d
    }

    static func forward(_ m: MailMessage, me: String) -> PhoneDraft {
        var d = PhoneDraft(from: me)
        d.subject = m.subject.lowercased().hasPrefix("fwd:") ? m.subject : "Fwd: \(m.subject)"
        d.quote = """
        ---------- Forwarded message ----------
        From: \(m.from)
        Date: \(m.date.formatted(date: .complete, time: .shortened))
        Subject: \(m.subject)
        To: \(m.to)

        \(MIME.plainText(m.html))
        """
        d.quoteHTML = PhoneQuote.forwardHTML(m)      // (4.5)
        return d
    }

    /// Whether Reply All would add anyone beyond the sender.
    static func canReplyAll(_ m: MailMessage, me: String, myAccounts: Set<String> = []) -> Bool {
        let d = reply(to: m, all: true, me: me, myAccounts: myAccounts)
        return !d.cc.isEmpty || splitAddresses(d.to).count > 1
    }

    /// The full text that goes out: your writing, the signature, then the quoted email.
    func finalBody(signature: String?) -> String {
        var out = body.trimmingCharacters(in: .newlines)
        if let s = signature?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { out += "\n\n" + s }
        if includeQuote && !quote.isEmpty { out += "\n\n" + quote }
        return out
    }

    /// (4.5) The formatted version that goes out alongside the plain one, when Markdown or a formatted quote is included.
    func finalHTML(signature: String?) -> String? {
        let sig = signature?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if useMarkdown {
            var out = MarkdownRenderer.html(from: body.trimmingCharacters(in: .newlines))
            var suffix = ""
            if !sig.isEmpty { suffix += "<br><br>" + PhoneQuote.text(sig) }
            if includeQuote, let q = quoteHTML, !q.isEmpty { suffix += "<br><br>" + q }
            if !suffix.isEmpty, let close = out.range(of: "</div>", options: .backwards) {
                out.insert(contentsOf: suffix, at: close.lowerBound)
            } else if !suffix.isEmpty {
                out += suffix
            }
            return out
        }
        guard includeQuote, let quoteHTML, !quoteHTML.isEmpty else { return nil }
        var out = PhoneQuote.text(body.trimmingCharacters(in: .newlines))
        if !sig.isEmpty { out += "<br><br>" + PhoneQuote.text(sig) }
        out += "<br><br>" + quoteHTML
        return "<div style=\"font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:14px;line-height:1.4\">\(out)</div>"
    }

    /// "Ann <a@x.com>, "Smith, Bo" <b@y.com>" → two people (commas inside quotes don't split).
    static func splitAddresses(_ s: String) -> [String] {
        var out: [String] = []
        var current = ""
        var quoted = false, angled = false
        for ch in s {
            switch ch {
            case "\"": quoted.toggle(); current.append(ch)
            case "<": angled = true; current.append(ch)
            case ">": angled = false; current.append(ch)
            case "," where !quoted && !angled, ";" where !quoted && !angled:
                let t = current.trimmingCharacters(in: .whitespaces)
                if !t.isEmpty { out.append(t) }
                current = ""
            default: current.append(ch)
            }
        }
        let t = current.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { out.append(t) }
        return out
    }
}

// MARK: - The writing sheet

struct PhoneCompose: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var draft: PhoneDraft
    @State private var original: PhoneDraft
    private let forwardFrom: MailMessage?
    private let isSavedDraft: Bool

    @State private var showCcBcc: Bool
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showFiles = false
    @State private var adding = false
    @State private var forwardLoaded = false
    @State private var confirmCancel = false
    @State private var confirmNoSubject = false
    @State private var showQuote = false
    @State private var quoteHeight: CGFloat = 120        // (4.5) the formatted earlier email's height
    @State private var problem: String?
    @FocusState private var focus: Field?
    @State private var sendLaterDate = Date().addingTimeInterval(3600)
    @State private var showSendLater = false
    @State private var showTemplates = false
    @State private var showAvailability = false
    @State private var pendingArchiveOnNoSubject = false
    @AppStorage(PhoneOutgoing.sendArchiveKey) private var sendArchiveDefault = false

    private var canArchiveReply: Bool {
        draft.threadID != nil && draft.threadAccount == draft.from
    }

    enum Field: Hashable { case to, cc, bcc, subject, body }

    /// Gmail won't take much more than this (attachments grow by a third when they're sent).
    private static let maxBytes = 18 * 1024 * 1024

    init(request: ComposeRequest, isSavedDraft: Bool) {
        _draft = State(initialValue: request.draft)
        _original = State(initialValue: request.draft)
        _showCcBcc = State(initialValue: !request.draft.cc.isEmpty || !request.draft.bcc.isEmpty)
        forwardFrom = request.forwardFrom
        self.isSavedDraft = isSavedDraft
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let failed = draft.failed {
                        Label("This didn't send last time: \(failed)", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                            .padding(.horizontal).padding(.vertical, 8)
                        Divider()
                    }
                    if model.accounts.count > 1 { fromRow; Divider() }
                    recipientRow("To", $draft.to, .to)
                    if showCcBcc {
                        recipientRow("Cc", $draft.cc, .cc)
                        recipientRow("Bcc", $draft.bcc, .bcc)
                    }
                    HStack {
                        TextField("Subject", text: $draft.subject)
                            .focused($focus, equals: .subject)
                            .submitLabel(.next)
                            .onSubmit { focus = .body }
                        if !showCcBcc {
                            Button("Cc/Bcc") { withAnimation { showCcBcc = true } }
                                .font(.footnote)
                        }
                    }
                    .padding(.horizontal).padding(.vertical, 10)
                    Divider()
                    TextField("Write your message", text: $draft.body, axis: .vertical)
                        .lineLimit(10...)
                        .focused($focus, equals: .body)
                        .padding(.horizontal).padding(.vertical, 10)
                    if let s = signature {
                        HStack(alignment: .top) {
                            Text(s).font(.subheadline).foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            if PhoneOutgoing.shared.signatures.count > 1 {
                                signatureMenu
                            }
                        }
                        .padding(.horizontal).padding(.bottom, 8)
                    } else if !PhoneOutgoing.shared.signatures.isEmpty {
                        signatureMenu
                            .padding(.horizontal).padding(.bottom, 8)
                    }
                    if !draft.attachments.isEmpty || adding { attachmentList }
                    if !draft.quote.isEmpty { quoteSection }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { cancel() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if canArchiveReply {
                        Menu {
                            Button { send(archive: false) } label: { Label("Send", systemImage: "paperplane.fill") }
                            Button { send(archive: true) } label: { Label("Send & Archive", systemImage: "archivebox.fill") }
                            Divider()
                            Button {
                                sendLaterDate = Date().addingTimeInterval(3600)
                                showSendLater = true
                            } label: { Label("Send Later…", systemImage: "clock.arrow.circlepath") }
                        } label: {
                            Image(systemName: sendArchiveDefault ? "archivebox.fill" : "paperplane.fill")
                        } primaryAction: {
                            send(archive: sendArchiveDefault)
                        }
                        .disabled(!draft.hasRecipients || adding)
                        .accessibilityLabel(sendArchiveDefault ? "Send and Archive" : "Send")
                    } else {
                        Button { send(archive: false) } label: { Image(systemName: "paperplane.fill") }
                            .disabled(!draft.hasRecipients || adding)
                            .accessibilityLabel("Send")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        sendLaterDate = Date().addingTimeInterval(3600)
                        showSendLater = true
                    } label: { Image(systemName: "clock.arrow.circlepath") }
                        .disabled(!draft.hasRecipients || adding)
                        .accessibilityLabel("Send Later")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    attachButtons
                    Spacer()
                    Button { focus = nil } label: { Image(systemName: "keyboard.chevron.compact.down") }
                        .accessibilityLabel("Hide Keyboard")
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    if focus == nil {
                        attachButtons
                        Spacer()
                        Button {
                            draft.trackReply.toggle()
                        } label: {
                            Image(systemName: draft.trackReply ? "hourglass.circle.fill" : "hourglass")
                        }
                        .tint(draft.trackReply ? .orange : .secondary)
                        .accessibilityLabel(draft.trackReply ? "Waiting for reply (on)" : "Wait for reply")
                        Button {
                            showTemplates = true
                        } label: {
                            Label("Templates", systemImage: "text.badge.plus")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button {
                            showAvailability = true
                        } label: {
                            Image(systemName: "calendar.badge.clock")
                        }
                        .accessibilityLabel("Insert meeting availability")
                        Button {
                            draft.useMarkdown.toggle()
                        } label: {
                            Label(draft.useMarkdown ? "Markdown" : "Plain", systemImage: draft.useMarkdown ? "text.alignleft" : "doc.plaintext")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
            .alert("Can't send yet", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(problem ?? "") }
            .confirmationDialog("Send without a subject?", isPresented: $confirmNoSubject, titleVisibility: .visible) {
                Button("Send Anyway") { finishSend(archive: pendingArchiveOnNoSubject) }
                Button("Add a Subject", role: .cancel) { focus = .subject }
            }
            .confirmationDialog("Keep this message?", isPresented: $confirmCancel, titleVisibility: .visible) {
                Button("Save Draft") { model.saveDraft(draft); dismiss() }
                Button(isSavedDraft ? "Delete Draft" : "Don't Save", role: .destructive) {
                    if isSavedDraft { model.deleteDraft(draft) }
                    dismiss()
                }
                Button("Keep Writing", role: .cancel) {}
            } message: {
                Text("A saved draft waits at the top of your Inbox, and in your Drafts folder on your Mac.")
            }
            .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { addFiles(urls) }
            }
            .onChange(of: photoItems) { _, items in
                guard !items.isEmpty else { return }
                Task { await addPhotos(items) }
            }
            .sheet(isPresented: $showSendLater) {
                NavigationStack {
                    Form {
                        Section {
                            DatePicker("Send at", selection: $sendLaterDate, in: Date()..., displayedComponents: [.date, .hourAndMinute])
                                .datePickerStyle(.wheel)
                        }
                        Section {
                            Button("Schedule") { sendLater() }
                                .disabled(sendLaterDate <= Date())
                            Text("The message will wait in the Outbox until that time. Pilot Mail must be open for it to send; missed sends go out next time you open the app.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .navigationTitle("Send Later")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showSendLater = false } }
                    }
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showTemplates) {
                NavigationStack {
                    List {
                        if TemplatesStore.shared.all.isEmpty {
                            Text("No templates yet. Save this message as a template to get started.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .listRowBackground(Color.clear)
                        } else {
                            ForEach(TemplatesStore.shared.all) { t in
                                Button {
                                    useTemplate(t)
                                    showTemplates = false
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(t.name.isEmpty ? "Untitled template" : t.name)
                                            .font(.headline)
                                            .foregroundStyle(.primary)
                                        if !t.subject.isEmpty {
                                            Text(t.subject)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(t.body.prefix(100))
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                    .padding(.vertical, 4)
                                }
                            }
                            .onDelete { indexSet in
                                for i in indexSet {
                                    let t = TemplatesStore.shared.all[i]
                                    TemplatesStore.shared.remove(id: t.id)
                                }
                            }
                        }
                        Section {
                            Button("Save This Message as Template") {
                                saveAsTemplate()
                                showTemplates = false
                            }
                            .disabled(draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .navigationTitle("Templates")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Done") { showTemplates = false } }
                    }
                }
                .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showAvailability) {
                PhoneAvailabilitySheet { text in
                    let sep = draft.body.isEmpty || draft.body.hasSuffix("\n") ? "" : "\n\n"
                    draft.body += sep + text + "\n"
                }
            }
        }
        .interactiveDismissDisabled(draft != original)
        .task { await loadForwardedAttachments() }
        .onAppear {
            if focus == nil { focus = draft.hasRecipients ? .body : .to }
        }
    }

    private var title: String {
        if draft.subject.lowercased().hasPrefix("re:") && draft.threadID != nil { return "Reply" }
        if draft.subject.lowercased().hasPrefix("fwd:") { return "Forward" }
        return "New Message"
    }

    private var signature: String? {
        model.signatureText(for: draft)
    }

    private var signatureMenu: some View {
        Menu {
            Button("No signature") { draft.signatureID = "" }
            ForEach(PhoneOutgoing.shared.signatures) { s in
                Button {
                    draft.signatureID = s.id
                } label: {
                    if (draft.signatureID ?? PhoneOutgoing.shared.defaultSignatureID(for: draft.from)) == s.id {
                        Label(s.name.isEmpty ? "Untitled" : s.name, systemImage: "checkmark")
                    } else {
                        Text(s.name.isEmpty ? "Untitled" : s.name)
                    }
                }
            }
        } label: {
            Label("Signature", systemImage: "signature")
                .font(.caption)
        }
    }

    // MARK: Rows

    private var fromRow: some View {
        HStack {
            Text("From").foregroundStyle(.secondary)
            Menu {
                ForEach(model.accounts) { a in
                    Button { draft.from = a.email } label: {
                        if a.email == draft.from { Label(a.email, systemImage: "checkmark") } else { Text(a.email) }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Circle().fill(model.color(draft.from)).frame(width: 8, height: 8)
                    Text(draft.from).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption2)
                }
            }
            Spacer()
        }
        .padding(.horizontal).padding(.vertical, 10)
    }

    /// (4.3) Where Return goes from a To, Cc or Bcc box.
    private func nextField(after field: Field) -> Field {
        switch field {
        case .to: return showCcBcc ? .cc : .subject
        case .cc: return .bcc
        default: return .subject
        }
    }

    private func recipientRow(_ label: String, _ text: Binding<String>, _ field: Field) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).foregroundStyle(.secondary)
                // (4.3) One line that scrolls sideways. The multi-line kind started with an empty second line,
                // and Return added more. Return now moves on to the next box.
                TextField("", text: text)
                    .submitLabel(.next)
                    .onSubmit { focus = nextField(after: field) }
                    .keyboardType(.emailAddress)
                    .textContentType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .focused($focus, equals: field)
                    .accessibilityLabel(label)
            }
            .padding(.horizontal).padding(.vertical, 10)
            if focus == field {
                let typed = Self.lastPart(text.wrappedValue)
                let found = model.suggestions(for: typed, excluding: text.wrappedValue)
                ForEach(found, id: \.self) { s in
                    Button {
                        text.wrappedValue = Self.replacingLastPart(text.wrappedValue, with: s)
                    } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(MIME.displayName(s).replacingOccurrences(of: "\"", with: "")).lineLimit(1)
                            if MIME.displayName(s) != s {
                                Text(MIME.address(s)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal).padding(.vertical, 6)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .background(Color(uiColor: .secondarySystemBackground))
                }
            }
            Divider()
        }
    }

    /// What you're typing now: the part after the last comma.
    private static func lastPart(_ s: String) -> String {
        guard let i = s.lastIndex(where: { $0 == "," || $0 == ";" }) else { return s }
        return String(s[s.index(after: i)...])
    }

    private static func replacingLastPart(_ s: String, with person: String) -> String {
        guard let i = s.lastIndex(where: { $0 == "," || $0 == ";" }) else { return person + ", " }
        return String(s[...i]) + " " + person + ", "
    }

    // MARK: Attachments

    private var attachButtons: some View {
        HStack(spacing: 18) {
            PhotosPicker(selection: $photoItems, maxSelectionCount: 10, matching: .images) {
                Image(systemName: "photo.on.rectangle")
            }
            .accessibilityLabel("Add Photos")
            Button { showFiles = true } label: { Image(systemName: "paperclip") }
                .accessibilityLabel("Add a File")
        }
        .disabled(adding)
    }

    private var attachmentList: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(draft.attachments.enumerated()), id: \.offset) { i, a in
                HStack {
                    Image(systemName: "doc")
                    Text(a.filename).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(ByteCountFormatter.string(fromByteCount: Int64(a.data.count), countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                    Button { withAnimation { _ = draft.attachments.remove(at: i) } } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Remove \(a.filename)")
                }
                .padding(8)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            }
            if adding {
                HStack { ProgressView(); Text("Adding attachments…").font(.footnote).foregroundStyle(.secondary) }
            }
            if draft.attachmentBytes > Self.maxBytes {
                Text("That's more than mail can carry (about 18 MB). Remove something, or share a link instead.")
                    .font(.footnote).foregroundStyle(.red)
            }
        }
        .padding(.horizontal).padding(.vertical, 8)
    }

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        adding = true
        for item in items {
            guard let data = try? await item.loadTransferable(type: Data.self) else { continue }
            // As JPEG: every phone and computer can open it, and it's smaller.
            let jpeg = UIImage(data: data)?.jpegData(compressionQuality: 0.8) ?? data
            let n = draft.attachments.filter { $0.filename.hasPrefix("Photo ") }.count + 1
            draft.attachments.append(MIME.OutgoingAttachment(filename: "Photo \(n).jpg", data: jpeg))
        }
        photoItems = []
        adding = false
    }

    private func addFiles(_ urls: [URL]) {
        for url in urls {
            let ok = url.startAccessingSecurityScopedResource()
            defer { if ok { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) {
                draft.attachments.append(MIME.OutgoingAttachment(filename: url.lastPathComponent, data: data))
            } else {
                problem = "Couldn't read \(url.lastPathComponent)."
            }
        }
    }

    /// Forwarding: the original's attachments come along.
    private func loadForwardedAttachments() async {
        guard !forwardLoaded, let m = forwardFrom, !m.attachments.isEmpty, draft.attachments.isEmpty else { return }
        forwardLoaded = true
        adding = true
        var failed: [String] = []
        for a in m.attachments {
            if let data = await model.attachmentData(a, account: m.account) {
                draft.attachments.append(MIME.OutgoingAttachment(filename: a.filename, data: data))
            } else {
                failed.append(a.filename)
            }
        }
        adding = false
        original = draft                    // the attachments alone aren't a change worth asking about
        if !failed.isEmpty { problem = "Couldn't add \(failed.joined(separator: ", ")). You can still send without it." }
    }

    // MARK: The email you're replying to

    private var quoteSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(draft.subject.lowercased().hasPrefix("fwd:") ? "Include the forwarded email" : "Include the email you're replying to",
                   isOn: $draft.includeQuote)
                .font(.footnote)
            if draft.includeQuote {
                Button(showQuote ? "Hide it" : "Show it") { withAnimation { showQuote.toggle() } }
                    .font(.footnote)
                if showQuote {
                    // (4.5) As it will look to them: formatted, if it was. Pictures from the web don't load here
                    // (they still go out with your reply), so nothing is fetched while you write.
                    if let html = draft.quoteHTML {
                        PhoneMessageWebView(html: html, inline: [:], allowRemote: false, height: $quoteHeight)
                            .frame(height: quoteHeight)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    } else {
                        Text(draft.quote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(.horizontal).padding(.vertical, 10)
    }

    // MARK: Send and cancel

    private func send(archive: Bool = false) {
        pendingArchiveOnNoSubject = archive
        if !validateDraft() { return }
        finishSend(archive: archive)
    }

    private func cancel() {
        if draft == original { dismiss(); return }
        focus = nil
        confirmCancel = true
    }

    private func sendLater() {
        pendingArchiveOnNoSubject = false
        guard sendLaterDate > Date() else { return }
        if !validateDraft() { showSendLater = false; return }
        showSendLater = false
        finishSend(at: sendLaterDate, archive: false)
    }

    /// Validates the draft and sets `problem` if there's an issue. Returns true if valid.
    private func validateDraft() -> Bool {
        let everyone = PhoneDraft.splitAddresses([draft.to, draft.cc, draft.bcc].joined(separator: ","))
        if let bad = everyone.first(where: { !Self.looksLikeAddress(MIME.address($0)) }) {
            problem = "“\(bad)” doesn't look like an email address. Check for a typo, or a missing comma between two people."
            return false
        }
        if draft.attachmentBytes > Self.maxBytes {
            problem = "The attachments are more than mail can carry (about 18 MB). Remove something, or share a link instead."
            return false
        }
        if draft.subject.trimmingCharacters(in: .whitespaces).isEmpty { confirmNoSubject = true; return false }
        return true
    }

    /// Insert a template into the message.
    private func useTemplate(_ t: MailTemplate) {
        let text = TemplatesStore.shared.fill(t.body, to: draft.to)
        if !t.subject.isEmpty && draft.subject.trimmingCharacters(in: .whitespaces).isEmpty {
            draft.subject = TemplatesStore.shared.fill(t.subject, to: draft.to)
        }
        if draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.body = text
        } else {
            draft.body += "\n\n" + text
        }
    }

    /// Save the current message as a template.
    private func saveAsTemplate() {
        var body = draft.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        body = TemplatesStore.shared.extractFirstNamePlaceholder(body, to: draft.to)
        let subject = draft.subject.trimmingCharacters(in: .whitespaces)
        let firstLine = body.split(separator: "\n").first { !$0.lowercased().hasPrefix("hi") && !$0.lowercased().hasPrefix("dear") }
        let name = subject.isEmpty ? String((firstLine ?? Substring(body)).prefix(40)) : subject
        TemplatesStore.shared.add(MailTemplate(name: name, subject: subject, body: body))
    }

    private func finishSend(at: Date? = nil, archive: Bool = false) {
        var d = draft
        d.failed = nil
        let archiveKey: String? = (archive && d.threadAccount == d.from && d.threadID != nil)
            ? "\(d.from)|\(d.threadID!)" : nil
        if let at {
            let sameAccount = d.threadAccount == d.from
            let raw = model.rawMessage(d)
            let threadID = sameAccount ? d.threadID : nil
            let scheduled = ScheduledSend(account: d.from, raw: raw, threadID: threadID,
                                          sendAt: at, subject: d.subject, to: d.to, draft: d, attachments: d.attachments,
                                          archiveThread: archiveKey)
            do {
                let item = try AnyScheduledSend(scheduled)
                PhoneOutgoing.shared.queue(item, showUndo: false)
            } catch {
                problem = "Couldn't schedule this message: \(error.localizedDescription)"
                return
            }
        } else {
            model.send(d, archiveThread: archiveKey)
        }
        dismiss()
    }

    private static func looksLikeAddress(_ a: String) -> Bool {
        let parts = a.split(separator: "@")
        return parts.count == 2 && parts[1].contains(".") && !a.contains(" ")
    }
}

// MARK: - The earlier email, with its formatting (4.5)
//
// The same as the Mac's QuotedEmail (8.2), with its own name so the two apps never clash: your reply goes
// out with the earlier email below it the way it arrived (bold, colours, links, pictures from the web).
// Pictures that were attached inside the earlier email ("inline" ones) don't come along, as on the Mac.

enum PhoneQuote {
    /// Text as HTML: special characters made safe, line breaks kept.
    static func text(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "\n", with: "<br>")
    }

    /// "On 27 Nov 2026, Anna wrote:" and the email in a quote bar.
    static func replyHTML(intro: String, html: String) -> String {
        text(intro) + "<br>"
            + "<blockquote type=\"cite\" style=\"margin:0 0 0 .8ex;border-left:2px solid #ccc;padding-left:1ex\">"
            + inner(html) + "</blockquote>"
    }

    /// The "Forwarded message" lines, then the email as it arrived.
    static func forwardHTML(_ m: MailMessage) -> String {
        let header = """
        ---------- Forwarded message ----------
        From: \(m.from)
        Date: \(m.date.formatted(date: .complete, time: .shortened))
        Subject: \(m.subject)
        To: \(m.to)
        """
        return text(header) + "<br><br>" + inner(m.html)
    }

    /// Just the email's content, safe to put inside another email: no page header, scripts or style sheets
    /// (those could restyle your own words), and plain-text emails keep their line breaks.
    static func inner(_ html: String) -> String {
        guard html.contains("<") else { return text(html) }
        var s = html
        if let open = s.range(of: "<body[^>]*>", options: [.regularExpression, .caseInsensitive]) {
            s = String(s[open.upperBound...])
            if let close = s.range(of: "</body>", options: [.caseInsensitive, .backwards]) {
                s = String(s[..<close.lowerBound])
            }
        }
        for pattern in ["<head[^>]*>[\\s\\S]*?</head>", "<script[^>]*>[\\s\\S]*?</script>", "<style[^>]*>[\\s\\S]*?</style>",
                        "<!DOCTYPE[^>]*>", "</?html[^>]*>", "<meta[^>]*>", "<link[^>]*>", "<title[^>]*>[\\s\\S]*?</title>"] {
            s = s.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        return s
    }
}
