import SwiftUI
import UniformTypeIdentifiers

/// The contents of a compose window. Saved with the window so it survives relaunching.
struct ComposeDraft: Codable, Hashable {
    var id = UUID()
    var from: String
    var to = ""
    var cc = ""
    var bcc = ""
    var subject = ""
    var body = ""                 // what you type
    var quote = ""                // the quoted / forwarded message, added below your signature
    var signatureID: String?      // nil = no signature
    var signatureChosen = false   // true once you pick one by hand (then switching From won't change it)
    var inReplyTo: String?
    var references: String?
    var threadID: String?
    var threadAccount: String?   // replies only stay threaded when sent from the same account

    static func new(from: String) -> ComposeDraft { ComposeDraft(from: from) }

    static func reply(to m: MailMessage, all: Bool, me: String) -> ComposeDraft {
        var d = ComposeDraft(from: me)
        let primary = m.replyTo.isEmpty ? m.from : m.replyTo
        if all {
            let others = (m.to + "," + m.cc).split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && MIME.address($0).lowercased() != me.lowercased()
                          && MIME.address($0).lowercased() != MIME.address(primary).lowercased() }
            d.to = primary
            d.cc = others.joined(separator: ", ")
        } else {
            d.to = primary
        }
        d.subject = m.subject.lowercased().hasPrefix("re:") ? m.subject : "Re: \(m.subject)"
        d.quote = quote(m)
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
        if !quote.isEmpty { out += "\n\n" + quote }
        return out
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
    @State private var showQuote = false
    let outgoing = Outgoing.shared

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
                ComposeField(label: "To", text: $draft.to, placeholder: "name@example.com, another@example.com")
                Divider()
                if showCc || !draft.cc.isEmpty || !draft.bcc.isEmpty {
                    ComposeField(label: "Cc", text: $draft.cc)
                    Divider()
                    ComposeField(label: "Bcc", text: $draft.bcc)
                    Divider()
                } else {
                    HStack {
                        Button("Add Cc / Bcc") { showCc = true }.buttonStyle(.link)
                        Spacer()
                    }
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    Divider()
                }
                ComposeField(label: "Subject", text: $draft.subject)
                Divider()
            }

            TextEditor(text: $draft.body)
                .font(.body)
                .padding(8)
                .frame(minHeight: 200)

            signatureArea

            if !draft.quote.isEmpty {
                DisclosureGroup(isExpanded: $showQuote) {
                    TextEditor(text: $draft.quote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(height: 140)
                } label: {
                    Text(draft.quote.hasPrefix("----------") ? "Forwarded message (included)" : "Quoted text (included)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12).padding(.bottom, 6)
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
        .navigationTitle(draft.subject.isEmpty ? "New Message" : draft.subject)
        .toolbar {
            ToolbarItem {
                Button { attach() } label: { Label("Attach", systemImage: "paperclip") }
            }
            ToolbarItem {
                Button { showLater = true } label: { Label("Send Later…", systemImage: "clock.arrow.circlepath") }
                    .labelStyle(.titleAndIcon)
                    .disabled(cannotSend)
                    .popover(isPresented: $showLater) { sendLaterPicker }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await send(at: nil) }
                } label: {
                    if sending { ProgressView().controlSize(.small) } else { Label("Send", systemImage: "paperplane.fill") }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(cannotSend)
                .help(outgoing.delaySeconds > 0 ? "Sends after \(SendDelay(rawValue: outgoing.delaySeconds)?.label ?? "a short delay") (you can Undo)" : "Send now")
            }
        }
        .onAppear {
            if draft.from.isEmpty { draft.from = model.accounts.first?.email ?? "" }
            if !draft.signatureChosen && draft.signatureID == nil { draft.signatureID = outgoing.defaultSignatureID(for: draft.from) }
            if let back = outgoing.returnedAttachments.removeValue(forKey: draft.id) { attachments = back }
        }
        .onChange(of: draft.from) {
            // Each account brings its own signature, unless you picked one yourself.
            if !draft.signatureChosen { draft.signatureID = outgoing.defaultSignatureID(for: draft.from) }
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
            }
            if let s = outgoing.signature(draft.signatureID), !s.text.isEmpty {
                Text(s.text)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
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
            HStack {
                Spacer()
                Button("Schedule") { showLater = false; Task { await send(at: laterDate) } }
                    .buttonStyle(.borderedProminent)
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
        for url in panel.urls {
            if let data = try? Data(contentsOf: url) {
                if data.count > 20_000_000 { model.errorMessage = "\(url.lastPathComponent) is too big to attach (limit about 20 MB)."; continue }
                attachments.append(.init(filename: url.lastPathComponent, data: data))
            }
        }
    }

    /// - Parameter at: a chosen time (Send Later), or nil for Send (which uses the delay from Settings, if any).
    private func send(at: Date?) async {
        let sameAccount = draft.from == draft.threadAccount
        let threadID = sameAccount ? draft.threadID : nil
        let body = draft.finalBody(signature: outgoing.signature(draft.signatureID)?.text)
        let delay = outgoing.delaySeconds

        if at != nil || delay > 0 {
            let raw = MIME.build(from: draft.from, to: draft.to, cc: draft.cc, bcc: draft.bcc, subject: draft.subject, body: body,
                                 inReplyTo: sameAccount ? draft.inReplyTo : nil, references: sameAccount ? draft.references : nil,
                                 attachments: attachments)
            let item = ScheduledSend(account: draft.from, raw: raw, threadID: threadID,
                                     sendAt: at ?? Date().addingTimeInterval(TimeInterval(delay)),
                                     subject: draft.subject, to: draft.to, draft: draft, attachments: attachments)
            outgoing.queue(item, showUndo: at == nil)
            dismiss()
            return
        }

        sending = true
        let replying = threadID.map { tid in
            MailMessage(id: "", threadID: tid, account: draft.from, from: "", fromName: "", to: "", cc: "",
                        subject: draft.subject, date: Date(), snippet: "", unread: false,
                        messageIDHeader: draft.inReplyTo ?? "", references: draft.references ?? "", replyTo: "",
                        html: "", attachments: [], inline: [:])
        }
        let ok = await model.send(from: draft.from, to: draft.to, cc: draft.cc, bcc: draft.bcc,
                                  subject: draft.subject, body: body, replyingTo: replying, attachments: attachments)
        sending = false
        if ok { dismiss() }
    }
}

/// A To / Cc / Bcc / Subject line. Text starts at the left edge.
/// The label shows while the field is empty; it fades out when you click in,
/// stays hidden once you've typed something, and comes back if you leave the field empty.
struct ComposeField: View {
    let label: String
    @Binding var text: String
    var placeholder: String = ""
    @FocusState private var focused: Bool

    private var showLabel: Bool { !focused && text.isEmpty }

    var body: some View {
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
        }
        .animation(.easeInOut(duration: 0.15), value: showLabel)
        .padding(.horizontal, 10).padding(.vertical, 7)
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .help(label)
    }
}
