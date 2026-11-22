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
    var body = ""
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
        d.body = "\n\n" + quote(m)
        d.inReplyTo = m.messageIDHeader
        d.references = m.references
        d.threadID = m.threadID
        d.threadAccount = m.account
        return d
    }

    static func forward(_ m: MailMessage, me: String) -> ComposeDraft {
        var d = ComposeDraft(from: me)
        d.subject = m.subject.lowercased().hasPrefix("fwd:") ? m.subject : "Fwd: \(m.subject)"
        d.body = """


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
}

struct ComposeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State var draft: ComposeDraft
    @State private var showCc = false
    @State private var attachments: [MIME.OutgoingAttachment] = []
    @State private var sending = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Picker("From", selection: $draft.from) {
                    ForEach(model.accounts) { Text($0.email).tag($0.email) }
                }
                TextField("To", text: $draft.to, prompt: Text("name@example.com, another@example.com"))
                if showCc || !draft.cc.isEmpty || !draft.bcc.isEmpty {
                    TextField("Cc", text: $draft.cc)
                    TextField("Bcc", text: $draft.bcc)
                } else {
                    Button("Add Cc / Bcc") { showCc = true }.buttonStyle(.link)
                }
                TextField("Subject", text: $draft.subject)
            }
            .formStyle(.grouped)
            .frame(height: showCc || !draft.cc.isEmpty ? 250 : 190)

            TextEditor(text: $draft.body)
                .font(.body)
                .padding(8)
                .frame(minHeight: 260)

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
        .frame(minWidth: 560, minHeight: 520)
        .navigationTitle(draft.subject.isEmpty ? "New Message" : draft.subject)
        .toolbar {
            ToolbarItem {
                Button { attach() } label: { Label("Attach", systemImage: "paperclip") }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button {
                    Task { await send() }
                } label: {
                    if sending { ProgressView().controlSize(.small) } else { Label("Send", systemImage: "paperplane.fill") }
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(draft.to.trimmingCharacters(in: .whitespaces).isEmpty || sending)
            }
        }
        .onAppear { if draft.from.isEmpty { draft.from = model.accounts.first?.email ?? "" } }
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

    private func send() async {
        sending = true
        let sameAccount = draft.from == draft.threadAccount
        let replying = (sameAccount ? draft.threadID : nil).map { tid in
            MailMessage(id: "", threadID: tid, account: draft.from, from: "", fromName: "", to: "", cc: "",
                        subject: draft.subject, date: Date(), snippet: "", unread: false,
                        messageIDHeader: draft.inReplyTo ?? "", references: draft.references ?? "", replyTo: "",
                        html: "", attachments: [], inline: [:])
        }
        let ok = await model.send(from: draft.from, to: draft.to, cc: draft.cc, bcc: draft.bcc,
                                  subject: draft.subject, body: draft.body, replyingTo: replying, attachments: attachments)
        sending = false
        if ok { dismiss() }
    }
}
