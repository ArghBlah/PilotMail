import SwiftUI
import UniformTypeIdentifiers

struct ThreadView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let conversation: Conversation
    @Binding var sheet: ActionSheet?

    @State private var messages: [MailMessage] = []
    @State private var expanded: Set<String> = []
    @State private var loading = true
    @State private var registry = WebViewRegistry()
    @State private var todoDraft: TodoDraft?
    @State private var editingTitle = false
    @State private var title = ""
    @State private var calmOpen = false
    @State private var revealed = false          // a "hard one" shows its messages once you choose
    @State private var heavy = false             // looks like a heavy email: offer calm view
    @State private var calm = CalmRead.shared

    var body: some View {
        let gated = calm.isHard(conversation) && !revealed
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    header
                    CalmThreadBanner(conversation: conversation, messages: messages)
                    if loading { ProgressView().frame(maxWidth: .infinity).padding() }
                    if gated && !loading {
                        CalmGate(openCalm: { calmOpen = true }, showOriginal: { revealed = true })
                    } else {
                        if heavy && !calm.isHard(conversation) {
                            HStack(spacing: 8) {
                                Image(systemName: "leaf").foregroundStyle(.green)
                                Text("This one might feel heavy. Calm view can read it for you first.")
                                Spacer(minLength: 0)
                                Button("Open in calm view") { calmOpen = true }.controlSize(.small)
                            }
                            .font(.callout)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color.green.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                        }
                        ForEach(messages) { m in
                        MessageCard(message: m,
                                    expanded: expanded.contains(m.id),
                                    registry: registry,
                                    toggle: { if expanded.contains(m.id) { expanded.remove(m.id) } else { expanded.insert(m.id) } },
                                    reply: { all in openWindow(value: ComposeDraft.reply(to: m, all: all, me: m.account)) },
                                    forward: { openWindow(value: ComposeDraft.forward(m, me: m.account)) },
                                    addTodo: { Task { await makeTodo(from: m) } },
                                    toggleUnread: { Task { await toggleUnread(m) } })
                        }
                    }
                }
                .padding(16)
            }
            .themedBackground()
            Divider()
            ActionBar(conversation: conversation, sheet: $sheet,
                      addTodo: { if let last = messages.last { Task { await makeTodo(from: last) } } })
        }
        .task {
            title = conversation.title
            messages = await model.loadMessages(conversation)
            loading = false
            // Swiped "To-do" on this conversation: start the new to-do right away.
            if model.pendingNewTodo == conversation.id, let last = messages.last {
                model.pendingNewTodo = nil
                await makeTodo(from: last)
            }
            heavy = CalmRead.seemsHeavy(conversation, messages) && !conversation.threads.contains { !$0.unsubscribe.isEmpty }
            // Open the newest message, plus any unread ones.
            expanded = Set(messages.suffix(1).map(\.id) + messages.filter(\.unread).map(\.id))
            // From a search: also open every message containing what you searched for, so the highlights are visible.
            if model.searchResults != nil, !model.highlightTerms.isEmpty {
                let terms = model.highlightTerms
                for m in messages {
                    let text = MIME.plainText(m.html) + " " + m.subject
                    if terms.contains(where: { text.localizedCaseInsensitiveContains($0) }) { expanded.insert(m.id) }
                }
            }
            // Counts as read only after 5 seconds on screen (cancelled if you click away first).
            await model.markReadAfterViewing(conversation)
            if !Task.isCancelled && !model.keepUnread.contains(conversation.id) {
                for i in messages.indices { messages[i].unread = false }
            }
        }
        .sheet(item: $todoDraft) { draft in
            TodoEditor(draft: draft)
        }
        .onChange(of: model.pendingNewTodo) {
            // Already open when you swiped "To-do" on it.
            if model.pendingNewTodo == conversation.id, !loading, let last = messages.last {
                model.pendingNewTodo = nil
                Task { await makeTodo(from: last) }
            }
        }
        .sheet(isPresented: $calmOpen) {
            CalmReadView(conversation: conversation, messages: messages, showOriginal: { revealed = true })
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                if editingTitle {
                    TextField("Conversation name", text: $title)
                        .onSubmit { model.renameGroup(conversation.id, to: title); editingTitle = false }
                        .textFieldStyle(.roundedBorder).font(.title2)
                } else {
                    Text(title).font(.title2.bold()).textSelection(.enabled)
                    if conversation.isMerged {
                        Button { editingTitle = true } label: { Image(systemName: "pencil") }
                            .buttonStyle(.borderless).help("Rename merged conversation")
                    }
                }
                Spacer()
                // Quick mail actions, like a traditional mail app.
                HStack(spacing: 4) {
                    Group {
                        Button { calmOpen = true } label: { Image(systemName: "leaf") }
                            .help("Calm view: the gist in plain words, what they're asking, and one tiny first step")
                            .disabled(messages.isEmpty)
                        Button { Task { await model.archive(conversation) } } label: { Image(systemName: "archivebox") }
                            .help("Archive (E)")
                        Button { Task { await model.spam(conversation) } } label: { Image(systemName: "xmark.octagon") }
                            .help("Report spam (!)")
                        Button { Task { await model.delete(conversation) } } label: { Image(systemName: "trash") }
                            .help("Delete (⌫)")
                        Button { Task { await model.setUnread(conversation, true) } } label: { Image(systemName: "envelope.badge") }
                            .help("Mark as unread (U)")
                        Button { Task { await model.moveToInbox(conversation) } } label: { Image(systemName: "tray") }
                            .help("Move to Inbox (I)")
                    }
                    .font(.system(size: 15, weight: .medium))
                    .imageScale(.large)
                }
                .pilotGlassButtons(classic: .bordered)   // Modern: Liquid Glass buttons
                .controlSize(.large)
            }
            Text("\(conversation.messageCount) message\(conversation.messageCount == 1 ? "" : "s") · \(conversation.participants.joined(separator: ", "))")
                .font(.callout).foregroundStyle(.secondary)
            FlowChips(meta: model.metas[conversation.id], todoCount: 0, overdue: false)
            if conversation.isMerged {
                DisclosureGroup("Merged from \(model.memberKeys(conversation.id).count) Gmail conversations") {
                    ForEach(model.memberKeys(conversation.id), id: \.self) { key in
                        HStack {
                            Text(subject(for: key)).font(.caption).lineLimit(1)
                            Spacer()
                            Button("Separate") { model.detach(threadKey: key, from: conversation.id) }
                                .controlSize(.small)
                        }
                    }
                    Button("Unmerge all") { model.unmerge(conversation.id) }.controlSize(.small)
                }
                .font(.caption)
            }
        }
        .padding(.bottom, 4)
    }

    private func subject(for key: String) -> String {
        messages.first { "\($0.account)|\($0.threadID)" == key }?.subject ?? key
    }

    /// Marks one message unread (or read again). The rest of the conversation is left alone.
    private func toggleUnread(_ m: MailMessage) async {
        let newValue = !m.unread
        if let i = messages.firstIndex(where: { $0.id == m.id }) { messages[i].unread = newValue }
        if newValue { expanded.remove(m.id) }   // collapse it, like Mail does
        await model.setMessageUnread(m, in: conversation, unread: newValue)
    }

    /// Writes a suggested to-do from the message (or from what you highlighted in it), then lets you edit it.
    private func makeTodo(from m: MailMessage) async {
        let highlighted = await registry.selectedText(in: m.id).trimmingCharacters(in: .whitespacesAndNewlines)
        var draft = TodoDraft(title: "Writing a suggestion…", conversation: conversation, message: m)
        draft.writing = true
        todoDraft = draft
        let text = highlighted.isEmpty ? MIME.plainText(m.html) : highlighted
        let suggestion = await TaskWriter.suggest(text: text, subject: m.subject, sender: m.fromName, highlighted: !highlighted.isEmpty)
        if todoDraft?.id == draft.id {
            todoDraft?.title = suggestion
            todoDraft?.writing = false
            if !highlighted.isEmpty { todoDraft?.notes = "From the email: “\(highlighted.prefix(500))”" }
        }
    }
}

// MARK: - One message

struct MessageCard: View {
    @Environment(AppModel.self) private var model
    let message: MailMessage
    let expanded: Bool
    let registry: WebViewRegistry
    let toggle: () -> Void
    let reply: (_ all: Bool) -> Void
    let forward: () -> Void
    let addTodo: () -> Void
    let toggleUnread: () -> Void

    @State private var height: CGFloat = 80
    @State private var allowRemote = UserDefaults.standard.bool(forKey: "alwaysLoadRemote")
    @State private var inlineData: [String: Data] = [:]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Reply, forward and the rest sit at the top of an open email (4.4.2), so you don't have to
            // scroll past a long message to answer it.
            if expanded {
                actionBar
                Divider()
            }
            Button(action: toggle) {
                HStack(alignment: .top) {
                    Circle().fill(model.accountColor(message.account)).frame(width: 28, height: 28)
                        .overlay(Text(String(message.fromName.prefix(1)).uppercased()).font(.caption.bold()).foregroundStyle(.white))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            if message.unread {
                                Circle().fill(Color.accentColor).frame(width: 7, height: 7).help("Unread")
                            }
                            Text(message.fromName).fontWeight(message.unread ? .bold : .semibold)
                            Spacer()
                            Text(message.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                        if expanded {
                            Text("To: \(message.to)\(message.cc.isEmpty ? "" : "  Cc: \(message.cc)")")
                                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        } else {
                            Text(message.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(message.unread ? "Mark This Message as Read" : "Mark This Message as Unread", action: toggleUnread)
            }

            if expanded {
                if !allowRemote && message.html.range(of: "src=[\"']?https?:", options: .regularExpression) != nil {
                    HStack {
                        Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                        Text("Remote images are blocked to protect your privacy.").font(.caption).foregroundStyle(.secondary)
                        Button("Load images") { allowRemote = true }.controlSize(.small)
                    }
                }
                MessageWebView(messageID: message.id, html: message.html, allowRemote: allowRemote,
                               inline: inlineData,
                               highlight: model.searchResults == nil ? [] : model.highlightTerms,
                               height: $height, registry: registry)
                    .frame(height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 6))

                if !message.attachments.isEmpty {
                    HStack {
                        ForEach(message.attachments) { a in
                            Button { Task { await save(a) } } label: {
                                Label("\(a.filename) (\(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file)))",
                                      systemImage: "paperclip")
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(.quaternary))
        .task(id: expanded) {
            if expanded && !message.inline.isEmpty && inlineData.isEmpty {
                inlineData = await model.loadInlineImages(message)
            }
        }
    }

    /// Reply, Reply All, Forward, Mark Unread, and the to-do button. When the reading pane is narrow,
    /// the buttons drop their names and show just their icons (the names are in the tooltips).
    private var actionBar: some View {
        ViewThatFits(in: .horizontal) {
            actionButtons(titled: true)
            actionButtons(titled: false)
        }
        .controlSize(.small)
        .pilotGlassButtons()
    }

    private func actionButtons(titled: Bool) -> some View {
        HStack {
            Button { reply(false) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                .help("Reply")
            Button { reply(true) } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
                .help("Reply All")
            Button(action: forward) { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                .help("Forward")
            Button(action: toggleUnread) {
                Label(message.unread ? "Mark Read" : "Mark Unread", systemImage: message.unread ? "envelope.open" : "envelope.badge")
            }
            .help("\(message.unread ? "Mark Read" : "Mark Unread"): changes just this message, not the whole conversation")
            Spacer(minLength: 8)
            Button(action: addTodo) { Label("Add to-do from this email", systemImage: "checklist.checked") }
                .help("Add to-do from this email. Tip: highlight a sentence first to turn just that request into a to-do")
        }
        .labelStyle(SwitchableLabelStyle(titled: titled))
    }

    private func save(_ a: AttachmentInfo) async {
        guard let data = await model.downloadAttachment(a, account: message.account) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = a.filename
        if panel.runModal() == .OK, let url = panel.url {
            do { try data.write(to: url) } catch { model.errorMessage = "Couldn't save: \(error.localizedDescription)" }
        }
    }
}

// MARK: - The Mail Pilot action bar

struct ActionBar: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    @Binding var sheet: ActionSheet?
    let addTodo: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            bar("Complete", "checkmark.circle", "Space") { Task { await model.complete(conversation) } }
            bar("Archive", "archivebox", "E") { Task { await model.archive(conversation) } }
            bar("Set Aside", "tray.and.arrow.down", "S") { Task { await model.setAside(conversation) } }
            bar("Remind", "bell", "R · 1–9") { sheet = .remind }
            bar("List", "folder.badge.plus", "L") { sheet = .project }
            bar("Tags", "tag", "T") { sheet = .tags }
            bar("Folder", "folder", "F") { sheet = .folder }
            bar("Spam", "xmark.octagon", "!") { Task { await model.spam(conversation) } }
            bar("Delete", "trash", "⌫") { Task { await model.delete(conversation) } }
            Spacer()
            Button(action: addTodo) { Label("New to-do", systemImage: "plus.circle.fill") }
                .pilotGlassButtons(prominent: true, classic: .borderedProminent)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.bar)
    }

    private func bar(_ title: String, _ icon: String, _ key: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Image(systemName: icon).font(.system(size: 15))
                Text(title).font(.caption)
                Text(key).font(.system(size: 9).monospaced()).foregroundStyle(.secondary)
            }
            .frame(minWidth: 54)
        }
        .buttonStyle(.borderless)
    }
}

// MARK: - Pickers opened from the action bar / keyboard

struct ActionPickerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let kind: ActionSheet
    let conversations: [Conversation]
    @State private var date = QuickTimes.morning(daysAhead: 1)
    @State private var newName = ""
    @State private var newColor = pilotPalette[0]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch kind {
            case .remind:
                Text("Remind me about this").font(.headline)
                Text("It leaves your inbox and comes back, unread, at this time.").font(.caption).foregroundStyle(.secondary)
                DatePicker("", selection: $date, in: Date()...).datePickerStyle(.graphical).labelsHidden()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], alignment: .leading) {
                    ForEach(QuickTimes.all, id: \.name) { qt in
                        Button(qt.name) { remind(qt.date) }.controlSize(.small)
                    }
                }
                HStack { Spacer(); Button("Cancel") { dismiss() }; Button("Remind") { remind(date) }.buttonStyle(.borderedProminent) }

            case .project:
                Text("Add to project").font(.headline)
                List {
                    ForEach(model.projects.filter { !$0.archived }) { p in
                        Button { for c in conversations { model.assign(c, project: p) }; dismiss() } label: {
                            Label(p.name, systemImage: "folder.fill").foregroundStyle(Color(hex: p.colorHex))
                        }.buttonStyle(.plain)
                    }
                    Button("No project") { for c in conversations { model.assign(c, project: nil) }; dismiss() }.buttonStyle(.plain)
                }
                .frame(height: 220)
                newItemRow(placeholder: "New project name") {
                    let p = model.createProject(newName, colorHex: newColor)
                    for c in conversations { model.assign(c, project: p) }
                    dismiss()
                }

            case .tags:
                Text("Tags").font(.headline)
                List {
                    ForEach(model.tags) { t in
                        let on = conversations.allSatisfy { model.metas[$0.id]?.tagIDs.contains(t.id) ?? false }
                        Button { for c in conversations { if on == (model.metas[c.id]?.tagIDs.contains(t.id) ?? false) { model.toggleTag(c, t) } } } label: {
                            HStack {
                                Image(systemName: on ? "checkmark.square.fill" : "square")
                                Circle().fill(Color(hex: t.colorHex)).frame(width: 10, height: 10)
                                Text(t.name)
                            }
                        }.buttonStyle(.plain)
                    }
                }
                .frame(height: 220)
                newItemRow(placeholder: "New tag name") {
                    let t = model.createTag(newName, colorHex: newColor)
                    for c in conversations { if !(model.metas[c.id]?.tagIDs.contains(t.id) ?? false) { model.toggleTag(c, t) } }
                    newName = ""
                }
                HStack { Spacer(); Button("Done") { dismiss() }.buttonStyle(.borderedProminent) }

            case .folder:
                Text("Move to folder").font(.headline)
                let accounts = Set(conversations.flatMap(\.accounts))
                if accounts.count > 1 {
                    Text("These conversations are in different accounts; choose one at a time.").foregroundStyle(.secondary)
                } else if let acct = accounts.first {
                    List(model.labels[acct] ?? [], id: \.id) { l in
                        Button(l.name) { Task { for c in conversations { await model.file(c, labelID: l.id) } }; dismiss() }
                            .buttonStyle(.plain)
                    }
                    .frame(height: 260)
                }
                HStack { Spacer(); Button("Cancel") { dismiss() } }
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    private func remind(_ d: Date) {
        Task { for c in conversations { await model.remind(c, at: d) } }
        dismiss()
    }

    private func newItemRow(placeholder: String, create: @escaping () -> Void) -> some View {
        HStack {
            Menu {
                ForEach(pilotPalette, id: \.self) { hex in Button(colorName(hex)) { newColor = hex } }
            } label: { Circle().fill(Color(hex: newColor)).frame(width: 14, height: 14) }
                .menuStyle(.borderlessButton).fixedSize()
            TextField(placeholder, text: $newName).textFieldStyle(.roundedBorder)
                .onSubmit { if !newName.trimmingCharacters(in: .whitespaces).isEmpty { create() } }
            Button("Add") { create() }.disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
        }
    }
}

func colorName(_ hex: String) -> String {
    ["#E4572E": "Red-orange", "#2E86AB": "Blue", "#3BB273": "Green", "#F3A712": "Amber",
     "#7768AE": "Purple", "#D1495B": "Rose", "#00A6A6": "Teal", "#6C757D": "Gray"][hex] ?? hex
}
