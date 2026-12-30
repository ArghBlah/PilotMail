import SwiftUI
import UniformTypeIdentifiers
import AppKit

/// The contents of a compose window. Saved with the window so it survives relaunching.
struct ComposeDraft: Codable, Hashable {
    var id = UUID()
    var from: String
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""                 // what you type (plain text)
    var richBody: Data?           // the same, with its formatting (RTF); nil when there's none (4.7)
    var quote = ""                // the quoted / forwarded message, added below your signature
    var signatureID: String?      // nil = no signature
    var signatureChosen = false   // true once you pick one by hand (then switching From won't change it)
    var inReplyTo: String?
    var references: String?
    var threadID: String?
    var threadAccount: String?   // replies only stay threaded when sent from the same account
    var trackReply: Bool?        // "Track the reply": add to Waiting On once sent (optional so older saved drafts still open)
    var plainText: Bool?         // (5.4) send as plain text only; nil = your setting (optional so older drafts still open)
    var quoteHTML: String?        // (8.2) the same earlier email with its formatting, sent as HTML; nil = use `quote` as text
    var leaveOutQuote: Bool?      // (8.2) true = don't send the earlier email (it's kept, so you can change your mind)
    // PGP options
    var pgpSign: Bool = false
    var pgpEncrypt: Bool = false
    var pgpSignKeyFingerprint: String?    // which private key to sign with
    var pgpEncryptKeyFingerprints: [String] = []  // recipient public keys

    // Markdown composition (stored as plain text in body, rendered to HTML for sending)
    var useMarkdown: Bool = false

    /// Plain text, or formatted (sent as HTML)?
    var isPlain: Bool { plainText ?? UserDefaults.standard.bool(forKey: "composePlain") }

    /// (8.2) The earlier email goes with this one.
    var includesQuote: Bool { leaveOutQuote != true && !quote.isEmpty }

    static func new(from: String) -> ComposeDraft { ComposeDraft(from: from) }

    static func reply(to m: MailMessage, all: Bool, me: String, myAccounts: Set<String> = []) -> ComposeDraft {
        var d = ComposeDraft(from: me)
        let mine = Set(myAccounts.map { $0.lowercased() }).union([me.lowercased()])
        let fromAddr = MIME.address(m.from).lowercased()
        let wroteIt = mine.contains(fromAddr)
        if wroteIt {
            // Replying to a message you sent (reply or forward): address the original recipients, never yourself.
            let origTo = MIME.splitAddressList(m.to)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && !mine.contains(MIME.address($0).lowercased()) }
            var seen = mine
            var dedupTo: [String] = []
            for p in origTo {
                let a = MIME.address(p).lowercased()
                if seen.insert(a).inserted { dedupTo.append(p) }
            }
            d.to = dedupTo.isEmpty ? m.to : dedupTo.joined(separator: ", ")
            if all {
                var dedupCc: [String] = []
                for p in MIME.splitAddressList(m.cc).map({ $0.trimmingCharacters(in: .whitespaces) }) where !p.isEmpty {
                    let a = MIME.address(p).lowercased()
                    if seen.insert(a).inserted { dedupCc.append(p) }
                }
                d.cc = dedupCc.joined(separator: ", ")
            }
        } else {
            let primary = m.replyTo.isEmpty ? m.from : m.replyTo
            d.to = primary
            if all {
                var seen = mine
                seen.insert(MIME.address(primary).lowercased())
                var others: [String] = []
                for p in MIME.splitAddressList(m.to + "," + m.cc).map({ $0.trimmingCharacters(in: .whitespaces) }) where !p.isEmpty {
                    let a = MIME.address(p).lowercased()
                    if seen.insert(a).inserted { others.append(p) }
                }
                d.cc = others.joined(separator: ", ")
            }
        }
        d.subject = m.subject.lowercased().hasPrefix("re:") ? m.subject : "Re: \(m.subject)"
        d.quote = quote(m)
        d.quoteHTML = QuotedEmail.replyHTML(intro: "On \(m.date.formatted(date: .abbreviated, time: .shortened)), \(m.fromName) wrote:", html: m.html)      // (8.2)
        d.inReplyTo = m.messageIDHeader
        d.references = m.references
        d.threadID = m.threadID
        d.threadAccount = m.account
        return d
    }

    static func forward(_ m: MailMessage, me: String) -> ComposeDraft {
        var d = ComposeDraft(from: me)
        d.subject = m.subject.lowercased().hasPrefix("fwd:") ? m.subject : "Fwd: \(m.subject)"
        d.quote = """
        ---------- Forwarded message ----------
        From: \(m.from)
        Date: \(m.date.formatted(date: .complete, time: .shortened))
        Subject: \(m.subject)
        To: \(m.to)

        \(MIME.plainText(m.html))
        """
        d.quoteHTML = QuotedEmail.forwardHTML(m)      // (8.2)
        return d
    }

    private static func quote(_ m: MailMessage) -> String {
        let text = MIME.plainText(m.html)
        let quoted = text.split(separator: "\n", omittingEmptySubsequences: false).map { "> \($0)" }.joined(separator: "\n")
        return "On \(m.date.formatted(date: .abbreviated, time: .shortened)), \(m.fromName) wrote:\n\(quoted)"
    }

    /// The full text that gets sent: your message, then the signature, then any quoted text.
    func finalBody(signature: String?) -> String {
        var out = body.trimmingCharacters(in: .newlines)
        if let s = signature?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { out += "\n\n" + s }
        if includesQuote { out += "\n\n" + quote }
        return out
    }

    /// The formatted (HTML) version, or nil when it can go as plain text: no formatting of yours, and no
    /// formatted earlier email to keep (8.2).
    @MainActor func finalHTML(signature: String?) -> String? {
        guard !isPlain else { return nil }
        let formattedQuote = includesQuote ? quoteHTML : nil
        var out: String

        // Markdown composition: render Markdown to HTML
        if useMarkdown {
            out = MarkdownRenderer.html(from: body.trimmingCharacters(in: .newlines))
        } else if let richBody, let a = NSAttributedString(rtf: richBody, documentAttributes: nil),
           a.string == body, RichText.hasFormatting(a) {
            // Leading and trailing blank lines, as in the plain version.
            let ns = a.string as NSString
            var start = 0, end = ns.length
            while start < end, ns.character(at: start) == 10 { start += 1 }
            while end > start, ns.character(at: end - 1) == 10 { end -= 1 }
            out = RichText.html(a.attributedSubstring(from: NSRange(location: start, length: end - start)))
        } else if formattedQuote != nil {
            out = RichText.plainHTML(body.trimmingCharacters(in: .newlines))
        } else {
            return nil
        }
        if let s = signature?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { out += "<br><br>" + RichText.plainHTML(s) }
        if let formattedQuote {
            out += "<br><br>" + formattedQuote
        } else if includesQuote {
            out += "<br><br>" + RichText.quoteHTML(quote)
        }
        return "<div style=\"font-family:-apple-system,Helvetica,Arial,sans-serif;font-size:14px;line-height:1.4\">\(out)</div>"
    }
}

struct ComposeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var draft: ComposeDraft
    @State private var showCc = false
    @State private var attachments: [MIME.OutgoingAttachment] = []
    @State private var sending = false
    @State private var showLater = false
    @State private var laterDate = QuickTimes.morning(daysAhead: 1)
    // Drafts (4.6)
    @State private var original: ComposeDraft?          // how it looked when the window opened
    @State private var finished = false                 // sent or discarded: don't save it again
    @State private var savedAt: Date?
    @State private var confirmDiscard = false
    @State private var host = HostWindow()
    @State private var richText = RichTextController()
    @State private var dropping = false                // (7.0) files being dragged over the window
    @State private var templateSaved = false           // (7.8)
    @State private var pgpPassphrase = ""            // for PGP sign/encrypt passphrase prompt
    @State private var showPGPPassphrase = false     // show passphrase prompt
    @State private var pgpPassphraseForSign = true   // true = sign, false = encrypt
    @State private var showAvailability = false
    @AppStorage(Outgoing.sendArchiveKey) private var sendArchiveDefault = false     // (7.8)
    let outgoing = Outgoing.shared
    let drafts = DraftStore.shared

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    Text("From:").foregroundStyle(.secondary)
                    Picker("From", selection: $draft.from) {
                        ForEach(model.accounts) { Text($0.email).tag($0.email) }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                Divider()
                HStack(alignment: .top, spacing: 0) {
                    ComposeField(label: "To", text: $draft.to, placeholder: "Start typing a name or address", addresses: true)
                    if !showCc && draft.cc.isEmpty && draft.bcc.isEmpty {
                        Button("Cc / Bcc") { withPilotAnimation { showCc = true } }
                            .buttonStyle(.plain)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .help("Show Cc and Bcc fields")
                    }
                }
                Divider()
                if showCc || !draft.cc.isEmpty || !draft.bcc.isEmpty {
                    ComposeField(label: "Cc", text: $draft.cc, addresses: true)
                    Divider()
                    ComposeField(label: "Bcc", text: $draft.bcc, addresses: true)
                    Divider()
                }
                ComposeField(label: "Subject", text: $draft.subject)
                Divider()
            }

            // (5.4) Rich text, Markdown, or plain text, for this message.
            HStack(spacing: 8) {
                if draft.isPlain {
                    Label("Plain text", systemImage: "doc.plaintext")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                    Spacer()
                } else if draft.useMarkdown {
                    Label("Markdown (sent as HTML)", systemImage: "text.alignleft")
                        .font(.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 10).padding(.vertical, 6)
                    Spacer()
                } else {
                    FormattingBar(controller: richText)
                }
                Menu {
                    Button {
                        setPlain(false); draft.useMarkdown = false
                    } label: {
                        if !draft.isPlain && !draft.useMarkdown { Label("Rich Text", systemImage: "checkmark") } else { Text("Rich Text") }
                    }
                    Button {
                        setPlain(false); draft.useMarkdown = true
                    } label: {
                        if !draft.isPlain && draft.useMarkdown { Label("Markdown", systemImage: "checkmark") } else { Text("Markdown") }
                    }
                    Button {
                        setPlain(true)
                    } label: {
                        if draft.isPlain { Label("Plain Text", systemImage: "checkmark") } else { Text("Plain Text") }
                    }
                } label: {
                    Text(draft.isPlain ? "Plain Text" : (draft.useMarkdown ? "Markdown" : "Rich Text"))
                        .font(.caption.weight(.medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .pilotTip("Rich text: bold, lists, links (sent as HTML). Markdown: write with Markdown syntax, sent as HTML. Plain text: just the words.")
                .padding(.trailing, 10)
            }
            .background(Color.primary.opacity(0.025))
            Divider()
            // (8.2) Your message on top, the earlier email underneath, the way other mail apps show it.
            // Drag the line between them to give either more room.
            if draft.quote.isEmpty {
                writingArea
            } else {
                VSplitView {
                    writingArea
                        .frame(minHeight: 170, idealHeight: 300)
                    QuotedEmailPanel(draft: $draft)
                        .frame(minHeight: 70, idealHeight: 240)
                }
            }

            if !attachments.isEmpty {
                ScrollView(.horizontal) {
                    HStack {
                        ForEach(Array(attachments.enumerated()), id: \.offset) { i, a in
                            HStack(spacing: 4) {
                                Image(systemName: "paperclip")
                                Text(a.filename).lineLimit(1)
                                Button { attachments.remove(at: i) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain)
                            }
                            .font(.caption)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.quaternary, in: Capsule())
                        }
                    }
                    .padding(.horizontal, 10)
                }
                .frame(height: 34)
            }
        }
        .frame(minWidth: 560, minHeight: 560)
        // (7.0) Drop files anywhere on the window to attach them.
        .dropDestination(for: URL.self) { urls, _ in
            addFiles(urls)
            return true
        } isTargeted: { dropping = $0 }
        .overlay { if dropping { DropToAttachOverlay() } }
        .background(HostWindowReader { host.window = $0; Self.widen($0) })      // (7.9) room for every button
        .navigationTitle(windowTitle)                 // (7.9) short, so it leaves the toolbar room
        .toolbar {
            ToolbarItem {
                Button { confirmDiscard = true } label: { Label("Discard", systemImage: "trash") }
                    .help("Throw this message away without sending it")
                    .confirmationDialog("Discard this message?", isPresented: $confirmDiscard) {
                        Button("Discard", role: .destructive) { discard() }
                    } message: {
                        Text("It won't be sent, and its draft is deleted.")
                    }
            }
            ToolbarItem {
                Button { attach() } label: { Label("Attach", systemImage: "paperclip") }
            }
            // (7.8) Ready-made messages and snippets.
            ToolbarItem {
                TemplateMenu(use: { useTemplate($0) }, saveCurrent: { saveAsTemplate() },
                             canSave: !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            ToolbarItem {
                Button { showAvailability = true } label: { Label("Availability", systemImage: "calendar.badge.clock") }
                    .help("Insert your free meeting times over the next 5 business days across all calendars")
                    .sheet(isPresented: $showAvailability) {
                        AvailabilitySheet { text in
                            let sep = draft.body.isEmpty || draft.body.hasSuffix("\n") ? "" : "\n\n"
                            draft.body += sep + text + "\n"
                            if !draft.isPlain { richText.insert(sep + text + "\n") }
                        }
                    }
            }
            ToolbarItem {
                Toggle(isOn: Binding(get: { draft.trackReply ?? false }, set: { draft.trackReply = $0 })) {
                    Label("Track the reply", systemImage: (draft.trackReply ?? false) ? "hourglass.circle.fill" : "hourglass")
                }
                .toggleStyle(.button)
                .help("Track the reply: shows under Waiting On and nudges you after \(CalmMail.shared.waitingDays) days if nobody answers")
            }
            ToolbarItem {
                Button { showLater = true } label: { Label("Send Later…", systemImage: "clock.arrow.circlepath") }
                    .disabled(cannotSend)
                    .help("Schedule this message to send later")
                    .popover(isPresented: $showLater) { sendLaterPicker }
            }
            // PGP Sign/Encrypt
            ToolbarItem {
                Menu {
                    Toggle("Sign", isOn: $draft.pgpSign)
                    Toggle("Encrypt", isOn: $draft.pgpEncrypt)
                    if draft.pgpSign {
                        Menu("Sign with…") {
                            ForEach(PGPManager.shared.privateKeys) { key in
                                Button {
                                    draft.pgpSignKeyFingerprint = key.fingerprint
                                } label: {
                                    if key.fingerprint == draft.pgpSignKeyFingerprint {
                                        Label(key.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(key.displayName)
                                    }
                                }
                            }
                            if PGPManager.shared.privateKeys.isEmpty {
                                Text("No private keys (Settings → Writing → Encryption)").foregroundStyle(.secondary)
                            }
                        }
                    }
                    if draft.pgpEncrypt {
                        Menu("Encrypt for…") {
                            let recipients = draft.to + (draft.cc.isEmpty ? "" : ", " + draft.cc) + (draft.bcc.isEmpty ? "" : ", " + draft.bcc)
                            let emails = MIME.splitAddressList(recipients).map { MIME.address($0).lowercased() }
                            ForEach(PGPManager.shared.publicKeys.filter { emails.contains($0.primaryEmail?.lowercased() ?? "") }) { key in
                                Button {
                                    if !draft.pgpEncryptKeyFingerprints.contains(key.fingerprint) {
                                        draft.pgpEncryptKeyFingerprints.append(key.fingerprint)
                                    } else {
                                        draft.pgpEncryptKeyFingerprints.removeAll { $0 == key.fingerprint }
                                    }
                                } label: {
                                    if draft.pgpEncryptKeyFingerprints.contains(key.fingerprint) {
                                        Label(key.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(key.displayName)
                                    }
                                }
                            }
                            if PGPManager.shared.publicKeys.isEmpty {
                                Text("No public keys (Settings → Writing → Encryption)").foregroundStyle(.secondary)
                            }
                        }
                    }
                } label: {
                    if draft.pgpSign || draft.pgpEncrypt {
                        Label(pgpToolbarLabel, systemImage: pgpToolbarIcon)
                            .labelStyle(.titleAndIcon)
                    } else {
                        Label("PGP", systemImage: pgpToolbarIcon)
                    }
                }
                .help("PGP sign and/or encrypt this message")
            }
            // (7.8) Replies get Send & Archive next to Send. Settings → Writing decides which one ⌘Return does.
            if isReply {
                ToolbarItem {
                    let archiveIsMain = sendArchiveDefault
                    Button {
                        Task { await send(at: nil, archive: !archiveIsMain) }
                    } label: {
                        Label(archiveIsMain ? "Send" : "Send & Archive", systemImage: archiveIsMain ? "paperplane" : "archivebox")
                    }
                    .labelStyle(.titleAndIcon)
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                    .disabled(cannotSend)
                    .help(archiveIsMain ? "Send, and keep the conversation in the Inbox (⇧⌘Return)"
                                        : "Send, then archive the conversation so it leaves the Inbox (⇧⌘Return)")
                }
            }
            ToolbarItem(placement: .confirmationAction) {
                let archive = isReply && sendArchiveDefault
                Button {
                    Task { await send(at: nil, archive: archive) }
                } label: {
                    if sending {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(archive ? "Send & Archive" : "Send", systemImage: archive ? "archivebox.fill" : "paperplane.fill")
                    }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(cannotSend)
                .help(sendHelp(archive: archive))
            }
        }
        .onAppear {
            if draft.from.isEmpty { draft.from = model.accounts.first?.email ?? "" }
            ContactBook.shared.harvest(model)
            drafts.model = model
            if !draft.signatureChosen && draft.signatureID == nil { draft.signatureID = outgoing.defaultSignatureID(for: draft.from) }
            if let back = outgoing.returnedAttachments.removeValue(forKey: draft.id) { attachments = back }
            // A window macOS reopened after a restart starts from what it held when it first opened.
            // If the draft was saved since, carry on from the saved version.
            if let saved = drafts.drafts.first(where: { $0.id == draft.id }) {
                draft = saved.draft
                if attachments.isEmpty { attachments = saved.attachments }
                savedAt = saved.savedAt
            }
            original = draft
            drafts.opened(draft.id) { [host] in
                host.window?.makeKeyAndOrderFront(nil)
                NSApp.activate()
            }
        }
        .onDisappear {
            drafts.closed(draft.id)
            saveDraft()                              // closing the window keeps what you wrote
        }
        .alert(pgpPassphraseForSign ? "PGP Sign Passphrase" : "PGP Encrypt Passphrase", isPresented: $showPGPPassphrase) {
            SecureField("Passphrase for private key", text: $pgpPassphrase)
            Button("Cancel") {
                pgpPassphrase = ""
                showPGPPassphrase = false
            }
            Button("OK") {
                showPGPPassphrase = false
            }
        } message: {
            Text("Enter the passphrase for your PGP private key to \(pgpPassphraseForSign ? "sign" : "encrypt") this message.")
        }
        // Saved a second after you stop typing (and whenever attachments change).
        .task(id: draft) {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            saveDraft()
        }
        .onChange(of: attachments) { saveDraft() }
        .onChange(of: draft.from) {
            // Each account brings its own signature, unless you picked one yourself.
            if !draft.signatureChosen { draft.signatureID = outgoing.defaultSignatureID(for: draft.from) }
        }
        .alert("Saved as a template", isPresented: $templateSaved) {
            Button("OK") {}
        } message: {
            Text("It's in the Templates menu now. To rename it or change the wording, go to Settings → Writing → Templates.")
        }
    }


    /// (8.2) Where you type, with your signature under it.
    private var writingArea: some View {
        VStack(spacing: 0) {
            if draft.useMarkdown {
                MarkdownEditor(text: $draft.body, onFiles: { addFiles($0) }, onPicture: { addPicture($0) })
                    .frame(minHeight: 120)
            } else {
                RichTextEditor(text: $draft.body, rich: $draft.richBody, controller: richText, plain: draft.isPlain,
                               onFiles: { addFiles($0) }, onPicture: { addPicture($0) })
                    .frame(minHeight: 120)
            }
            signatureArea
        }
    }

    // MARK: Templates and Send & Archive (7.8)

    /// A reply (or reply all): there's a conversation to archive.
    private var isReply: Bool { draft.threadID != nil && draft.threadAccount != nil }

    private func sendHelp(archive: Bool) -> String {
        let first = archive ? "Send, then archive the conversation. " : ""
        let when: String
        if outgoing.delaySeconds > 0 {
            when = "Sends after \(SendDelay(rawValue: outgoing.delaySeconds)?.label ?? "a short delay") (you can Undo)"
        } else {
            when = "Sends now"
        }
        return first + when + " (⌘Return)"
    }

    // MARK: Window size and title (7.9)

    /// Wide enough that Send, Send & Archive and the rest all show, instead of folding into ».
    static let comfortableWidth: CGFloat = 780

    /// A writing window that opens narrower than that (macOS remembers sizes) is widened once, as it opens.
    /// You can still make it narrower yourself afterwards.
    private static func widen(_ window: NSWindow?) {
        guard let window, window.frame.width < comfortableWidth else { return }
        let room = window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? window.frame
        var f = window.frame
        f.size.width = min(comfortableWidth, room.width)
        if f.maxX > room.maxX { f.origin.x = max(room.minX, room.maxX - f.width) }
        window.setFrame(f, display: true)
    }

    /// "Reply to Anna", "Forward", "New Message": short, because a long subject in the title bar
    /// pushed the buttons into the » menu. The subject is right there in the window anyway.
    private var windowTitle: String {
        let kind = draft.subject.lowercased().hasPrefix("fwd:") ? "Forward" : (isReply ? "Reply" : "New Message")
        let first = Templates.firstName(Templates.recipientName(draft.to))
        return first == "there" || kind == "Forward" ? kind : "\(kind) to \(first)"
    }

    // PGP toolbar state
    private var pgpToolbarLabel: String {
        var parts: [String] = []
        if draft.pgpSign { parts.append("Sign") }
        if draft.pgpEncrypt { parts.append("Encrypt") }
        return parts.isEmpty ? "PGP" : parts.joined(separator: " + ")
    }

    private var pgpToolbarIcon: String {
        if draft.pgpSign && draft.pgpEncrypt { return "lock.fill" }
        if draft.pgpSign { return "signature" }
        if draft.pgpEncrypt { return "lock" }
        return "lock.slash"
    }

    /// An empty message gets the whole template (and its subject, if the subject is still empty).
    /// Otherwise it goes in where the cursor is.
    private func useTemplate(_ t: MailTemplate) {
        let text = Templates.shared.fill(t.body, to: draft.to)
        if !t.subject.isEmpty && draft.subject.trimmingCharacters(in: .whitespaces).isEmpty {
            draft.subject = Templates.shared.fill(t.subject, to: draft.to)
        }
        if draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.richBody = nil
            draft.body = text
        } else {
            richText.insert(text)
        }
    }

    /// Turns what you've written into a template. The person's first name becomes {first name}.
    private func saveAsTemplate() {
        var body = draft.body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        body = Templates.shared.extractFirstNamePlaceholder(body, to: draft.to)
        let subject = isReply ? "" : draft.subject
        let firstLine = body.split(separator: "\n").first { !$0.lowercased().hasPrefix("hi") && !$0.lowercased().hasPrefix("dear") }
        let name = subject.isEmpty ? String((firstLine ?? Substring(body)).prefix(40)) : subject
        Templates.shared.add(MailTemplate(name: name, subject: subject, body: body))
        templateSaved = true
    }

    // MARK: Drafts (4.6)

    /// Whether there's anything worth keeping: something you typed or changed, or an attachment.
    private var hasContent: Bool {
        guard let o = original else { return false }
        let typed = !draft.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let changed = draft.to != o.to || draft.cc != o.cc || draft.bcc != o.bcc
            || draft.subject != o.subject || draft.quote != o.quote || draft.leaveOutQuote != o.leaveOutQuote
        return typed || changed || !attachments.isEmpty
    }

    /// (5.4) Switches between rich text, Markdown, and plain text. Going plain asks first if there's formatting to lose.
    private func setPlain(_ on: Bool) {
        guard on != draft.isPlain else { return }
        guard on else { draft.plainText = false; draft.useMarkdown = false; return }
        let formatted = draft.richBody.flatMap { NSAttributedString(rtf: $0, documentAttributes: nil) }
            .map { RichText.hasFormatting($0) } ?? false
        guard formatted else {
            richText.clearAllFormatting()
            draft.plainText = true
            draft.useMarkdown = false
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let alert = NSAlert()
            alert.messageText = "Switch to plain text?"
            alert.informativeText = "Bold, italics and underlining are removed, and links become plain words (a link's web address is only kept if it's written out in the text)."
            alert.addButton(withTitle: "Switch to Plain Text")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                richText.clearAllFormatting()
                draft.plainText = true
                draft.useMarkdown = false
            }
        }
    }

    /// Switches to/from Markdown mode
    private func setMarkdown(_ on: Bool) {
        guard on != draft.useMarkdown else { return }
        if on {
            draft.useMarkdown = true
            draft.plainText = false
            draft.richBody = nil  // Markdown uses plain text, not RTF
        } else {
            draft.useMarkdown = false
        }
    }

    private func saveDraft() {
        guard !finished, original != nil else { return }
        if hasContent || drafts.contains(draft.id) {
            drafts.save(draft, attachments: attachments)
            savedAt = Date()
        }
    }

    private func discard() {
        finished = true
        drafts.remove(draft.id)
        // Close the window itself. (Called from the "Discard?" question, `dismiss` only closed the question.)
        let w = host.window
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            if let w { w.performClose(nil) } else { dismiss() }
        }
    }

    private var savedNote: some View {
        Group {
            if let savedAt {
                let inGmail = DraftStore.gmailOn && drafts.drafts.first { $0.id == draft.id }?.gmailAccount == draft.from
                Label("Draft saved \(savedAt.formatted(date: .omitted, time: .shortened))\(inGmail ? " · also in Gmail" : "")",
                      systemImage: "checkmark.icloud")
                    .labelStyle(.titleAndIcon)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .help(inGmail
                          ? "Close the window any time: it's under Drafts in the sidebar, and in this account's Drafts folder in Gmail"
                          : "Close the window any time: it's under Drafts in the sidebar")
            }
        }
    }

    private var cannotSend: Bool { draft.to.trimmingCharacters(in: .whitespaces).isEmpty || sending }

    private var signatureArea: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Menu {
                    Button("No signature") { draft.signatureID = nil; draft.signatureChosen = true }
                    if !outgoing.signatures.isEmpty { Divider() }
                    ForEach(outgoing.signatures) { s in
                        Button {
                            draft.signatureID = s.id; draft.signatureChosen = true
                        } label: {
                            if s.id == draft.signatureID { Label(s.name, systemImage: "checkmark") } else { Text(s.name) }
                        }
                    }
                    Divider()
                    SettingsLink { Text("Edit signatures…") }
                } label: {
                    Label("Signature: \(outgoing.signature(draft.signatureID)?.name ?? "None")", systemImage: "signature")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Spacer()
                savedNote
            }
            if let s = outgoing.signature(draft.signatureID), !s.text.isEmpty {
                Text(s.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.06)))
            }
        }
        .padding(.horizontal, 12).padding(.bottom, 6)
    }

    private var sendLaterPicker: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Send later").font(.headline)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], alignment: .leading) {
                ForEach(QuickTimes.all, id: \.name) { qt in
                    Button(qt.name) { showLater = false; Task { await send(at: qt.date) } }.controlSize(.small)
                }
            }
            Divider()
            DatePicker("Custom", selection: $laterDate, in: Date()...)
                .datePickerStyle(.stepperField)
            HStack {
                Spacer()
                Button("Schedule") { showLater = false; Task { await send(at: laterDate) } }
                    .pilotGlassButtons(prominent: true, classic: .borderedProminent)
            }
            Label("Your Mac needs to be on and Pilot Mail running at that time. If it isn't, the message goes out the next time Pilot Mail opens.",
                  systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
        }
        .padding()
        .frame(width: 360)
    }

    private func attach() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK else { return }
        addFiles(panel.urls)
    }

    /// (7.0) From the Attach button, a drop, or ⌘V.
    private func addFiles(_ urls: [URL]) {
        attachments += AttachmentFiles.outgoing(from: urls, model: model)
    }

    private func addPicture(_ data: Data) {
        if let a = AttachmentFiles.picture(data) { attachments.append(a) }
    }

    /// - Parameter at: a chosen time (Send Later), or nil for Send (which uses the delay from Settings, if any).
    /// - Parameter archive: (7.8) Send & Archive: once it has gone, the conversation leaves the Inbox.
    private func send(at: Date?, archive: Bool = false) async {
        // (8.3) A second ⌘Return while this one is still going does nothing (no double sends or double queueing).
        guard !sending else { return }
        sending = true
        let sameAccount = draft.from == draft.threadAccount
        let threadID = sameAccount ? draft.threadID : nil
        let archiveKey: String? = archive ? draft.threadAccount.flatMap { a in draft.threadID.map { "\(a)|\($0)" } } : nil

        // Build the message body
        let plainBody = draft.finalBody(signature: outgoing.signature(draft.signatureID)?.text)
        let htmlBody = draft.finalHTML(signature: outgoing.signature(draft.signatureID)?.text)
        let delay = outgoing.delaySeconds

        // Apply PGP if requested
        var finalBody = plainBody
        var finalHTML = htmlBody
        if draft.pgpSign || draft.pgpEncrypt {
            let pgpManager = PGPManager.shared

            // Build MIME message first
            let mimeMessage = MIME.build(from: draft.from, to: draft.to, cc: draft.cc, bcc: draft.bcc, subject: draft.subject, body: plainBody,
                                         html: htmlBody,
                                         inReplyTo: sameAccount ? draft.inReplyTo : nil, references: sameAccount ? draft.references : nil,
                                         attachments: attachments)

            // Apply PGP with passphrase handling
            do {
                let signKeyFP = draft.pgpSign ? (draft.pgpSignKeyFingerprint ?? pgpManager.findPrivateKey(for: draft.from)?.fingerprint) : nil
                let encryptKeyFPs = draft.pgpEncrypt ? draft.pgpEncryptKeyFingerprints : []

                var dataForNextStep = Data(mimeMessage.utf8)
                var passphrase: String? = nil

                if draft.pgpSign, let signKeyFP {
                    // Try signing without passphrase first; if it fails with bad passphrase, prompt user
                    var signResult = try await pgpManager.sign(data: dataForNextStep, keyFingerprint: signKeyFP, armor: true, detach: false, passphrase: nil)
                    if !signResult.success, let err = signResult.error?.lowercased(),
                       err.contains("bad passphrase") || err.contains("no passphrase") || err.contains("passphrase") {
                        // Prompt for passphrase
                        pgpPassphraseForSign = true
                        showPGPPassphrase = true
                        // Wait for user to enter passphrase
                        while showPGPPassphrase {
                            try? await Task.sleep(for: .milliseconds(100))
                        }
                        if pgpPassphrase.isEmpty {
                            sending = false
                            model.errorMessage = "PGP sign cancelled: passphrase required"
                            return
                        }
                        passphrase = pgpPassphrase
                        pgpPassphrase = ""
                        signResult = try await pgpManager.sign(data: dataForNextStep, keyFingerprint: signKeyFP, armor: true, detach: false, passphrase: passphrase)
                    }
                    if signResult.success, let signedData = signResult.data {
                        // Use the raw signed data for the next step (encrypt), not the armored string
                        dataForNextStep = signedData
                        // For display/storage, use armored version
                        finalBody = String(data: signedData, encoding: .utf8) ?? mimeMessage
                        finalHTML = nil  // Signed message is one blob
                    } else {
                        throw NSError(domain: "PGP", code: -1, userInfo: [NSLocalizedDescriptionKey: signResult.error ?? "Signing failed"])
                    }
                }

                if draft.pgpEncrypt && !encryptKeyFPs.isEmpty {
                    // For encrypt with sign, we might need passphrase for the signing key
                    var encryptPassphrase: String? = nil
                    if draft.pgpSign, signKeyFP != nil {
                        // Check if the signing key needs a passphrase by trying a quick operation
                        // (We already handled it above, so just use the same passphrase if needed)
                        encryptPassphrase = passphrase
                    }
                    // Use the raw data from signing (or original MIME) for encryption
                    let result = try await pgpManager.encrypt(data: dataForNextStep, recipientFingerprints: encryptKeyFPs, armor: true, sign: false, passphrase: encryptPassphrase)
                    if result.success, let encryptedData = result.data {
                        finalBody = String(data: encryptedData, encoding: .utf8) ?? ""
                        finalHTML = nil  // Encrypted message is one blob
                    } else {
                        // If encryption fails due to passphrase, prompt
                        if let err = result.error?.lowercased(),
                           err.contains("bad passphrase") || err.contains("no passphrase") || err.contains("passphrase") {
                            pgpPassphraseForSign = false
                            showPGPPassphrase = true
                            while showPGPPassphrase {
                                try? await Task.sleep(for: .milliseconds(100))
                            }
                            if pgpPassphrase.isEmpty {
                                sending = false
                                model.errorMessage = "PGP encrypt cancelled: passphrase required"
                                return
                            }
                            let retryResult = try await pgpManager.encrypt(data: dataForNextStep, recipientFingerprints: encryptKeyFPs, armor: true, sign: false, passphrase: pgpPassphrase)
                            pgpPassphrase = ""
                            if retryResult.success, let encryptedData = retryResult.data {
                                finalBody = String(data: encryptedData, encoding: .utf8) ?? ""
                                finalHTML = nil
                            } else {
                                throw NSError(domain: "PGP", code: -1, userInfo: [NSLocalizedDescriptionKey: retryResult.error ?? "Encryption failed"])
                            }
                        } else {
                            throw NSError(domain: "PGP", code: -1, userInfo: [NSLocalizedDescriptionKey: result.error ?? "Encryption failed"])
                        }
                    }
                }
            } catch {
                sending = false
                model.errorMessage = "PGP error: \(error.localizedDescription)"
                return
            }
        }

        if at != nil || delay > 0 {
            let raw = finalHTML != nil ? MIME.build(from: draft.from, to: draft.to, cc: draft.cc, bcc: draft.bcc, subject: draft.subject, body: finalBody,
                                         html: finalHTML,
                                         inReplyTo: sameAccount ? draft.inReplyTo : nil, references: sameAccount ? draft.references : nil,
                                         attachments: attachments) : finalBody
            let scheduled = ScheduledSend(account: draft.from, raw: raw, threadID: threadID,
                                         sendAt: at ?? Date().addingTimeInterval(TimeInterval(delay)),
                                         subject: draft.subject, to: draft.to, draft: draft, attachments: attachments,
                                         archiveThread: archiveKey)
            guard let item = try? AnyScheduledSend(scheduled) else {
                sending = false
                model.errorMessage = "Couldn't queue this message for sending."
                return
            }
            outgoing.queue(item, showUndo: at == nil)
            // The outbox holds it now (Undo brings the window back, and the draft with it).
            finished = true
            drafts.remove(draft.id)
            dismiss()
            return
        }

        let replying = threadID.map { tid in
            MailMessage(id: "", threadID: tid, account: draft.from, from: "", fromName: "", to: "", cc: "",
                        subject: draft.subject, date: Date(), snippet: "", unread: false,
                        messageIDHeader: draft.inReplyTo ?? "", references: draft.references ?? "", replyTo: "",
                        html: "", attachments: [], inline: [:])
        }
        let ok = await model.send(from: draft.from, to: draft.to, cc: draft.cc, bcc: draft.bcc,
                                  subject: draft.subject, body: finalBody, html: finalHTML, replyingTo: replying, attachments: attachments)
        sending = false
        if ok {
            model.noteSent(draft, threadID: threadID)      // (8.3) contacts and Waiting On only once it has really gone
            finished = true
            drafts.remove(draft.id)
            if let archiveKey {
                let m = model
                Task { await m.archiveAfterSending(archiveKey) }
            }
            dismiss()
        }
    }
}

extension AppModel {
    /// (7.8) Send & Archive: the conversation (with any merged into it) leaves the Inbox once your reply has gone.
    /// - Parameter key: "account|threadID" of the conversation you replied to.
    func archiveAfterSending(_ key: String) async {
        if let c = conversations(from: inboxThreads).first(where: { $0.threads.contains { $0.id == key } }) {
            await archive(c)
        } else {
            // Not in the Inbox list right now (e.g. you replied from a search): just take it out of the Inbox.
            await relabel(key: groupKey(for: key) ?? key, remove: ["INBOX"])      // (8.3) no empty conversation needed
        }
    }

    /// (8.3) Once a message has really gone: remember who you wrote to (for suggestions and the Screener),
    /// and start Waiting On if you asked to track the reply. Not before, so a failed send or an Undo leaves no trace.
    func noteSent(_ draft: ComposeDraft, threadID: String?) {
        ContactBook.shared.recordSent([draft.to, draft.cc, draft.bcc])
        if draft.trackReply == true {
            let key = threadID.map { "\(draft.from)|\($0)" }
            CalmMail.shared.trackAfterSending(account: draft.from, subject: draft.subject,
                                              threadKey: key.map { groupKey(for: $0) ?? $0 })
        }
    }
}

/// A To / Cc / Bcc / Subject line. Text starts at the left edge.
/// The label shows while the field is empty; it fades out when you click in,
/// stays hidden once you've typed something, and comes back if you leave the field empty.
/// Address fields (`addresses: true`) also suggest people you write to, narrowing as you type.
struct ComposeField: View {
    let label: String
    @Binding var text: String
    var placeholder: String = ""
    var addresses = false
    @FocusState private var focused: Bool
    @State private var suggestions: [Contact] = []
    @State private var highlighted = 0
    @State private var dismissed = false      // Esc closes the list until you type again
    @State private var navigating = false     // you've moved through the list with ↑↓, so Delete removes the highlighted person

    private var showLabel: Bool { !focused && text.isEmpty }
    private var showList: Bool { addresses && focused && !dismissed && !suggestions.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
        HStack(spacing: 6) {
            if showLabel {
                Text("\(label):")
                    .foregroundStyle(.secondary)
                    .transition(.opacity)
            }
            TextField("", text: $text, prompt: focused && !placeholder.isEmpty ? Text(placeholder) : nil)
                .textFieldStyle(.plain)
                .multilineTextAlignment(.leading)
                .focused($focused)
                .accessibilityLabel(label)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onChange(of: text) { dismissed = false; navigating = false; refresh() }
                .onChange(of: focused) { if focused { refresh() } }
                .onKeyPress(.downArrow) {
                    guard showList else { return .ignored }
                    if navigating { highlighted = min(highlighted + 1, suggestions.count - 1) }
                    navigating = true; return .handled
                }
                .onKeyPress(.upArrow) {
                    guard showList else { return .ignored }
                    navigating = true
                    highlighted = max(highlighted - 1, 0); return .handled
                }
                .onKeyPress(.return) {
                    guard showList, suggestions.indices.contains(highlighted) else { return .ignored }
                    pick(suggestions[highlighted]); return .handled
                }
                .onKeyPress(.tab) {
                    guard showList, suggestions.indices.contains(highlighted) else { return .ignored }
                    pick(suggestions[highlighted]); return .handled
                }
                .onKeyPress(.escape) {
                    guard showList else { return .ignored }
                    dismissed = true; return .handled
                }
                // Delete (or ⌦) on a highlighted suggestion removes that person from suggestions.
                // While you're just typing, Delete edits the text as usual.
                .onKeyPress(keys: [.delete, .deleteForward]) { _ in
                    guard showList, navigating, suggestions.indices.contains(highlighted) else { return .ignored }
                    forget(suggestions[highlighted]); return .handled
                }
        }
        .animation(.easeInOut(duration: 0.15), value: showLabel)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .help(label)
            if showList {
                AddressSuggestions(items: suggestions, highlighted: navigating ? highlighted : -1, pick: pick, forget: forget)
                    .padding(.leading, 8).padding(.bottom, 6)
            }
        }
    }

    /// What you're typing now: the part after the last comma.
    private var currentWord: String {
        let parts = MIME.splitAddressList(text, keepEmpty: true)      // (8.3)
        return String(parts.last ?? "").trimmingCharacters(in: .whitespaces)
    }

    private func refresh() {
        guard addresses, focused else { suggestions = []; return }
        let word = currentWord
        // Once a full "Name <address>" is in place there's nothing left to suggest.
        if word.contains(">") { suggestions = []; return }
        let already = Set(ContactBook.split(text).map { $0.1.lowercased() })
        // Nothing until you start typing.
        guard !word.isEmpty else { suggestions = []; return }
        suggestions = ContactBook.shared.suggestions(for: word, excluding: already, limit: 6)
        highlighted = 0
    }

    private func pick(_ c: Contact) {
        var parts = MIME.splitAddressList(text, keepEmpty: true)      // (8.3)
        if parts.isEmpty { parts = [""] }
        parts[parts.count - 1] = ContactBook.formatted(c)
        text = parts.filter { !$0.isEmpty }.joined(separator: ", ") + ", "
        DispatchQueue.main.async { refresh() }
    }

    /// Removes someone from suggestions (they come back only if you write to them again).
    private func forget(_ c: Contact) {
        ContactBook.shared.forget(c.address)
        suggestions.removeAll { $0.address == c.address }
        highlighted = min(highlighted, max(0, suggestions.count - 1))
        if suggestions.isEmpty { navigating = false }
    }
}
