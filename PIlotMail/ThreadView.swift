import SwiftUI
import UniformTypeIdentifiers
import Combine

/// Preference key for tracking scroll offset
struct ScrollOffsetKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// Reading progress tracked per conversation
@MainActor
@Observable
final class ReadingProgress {
    static let shared = ReadingProgress()
    private var progress: [String: Double] = [:]  // conversationID -> 0.0-1.0
    private var lastPosition: [String: CGFloat] = [:]  // conversationID -> scroll position

    private init() {}

    func progress(for conversationID: String) -> Double {
        progress[conversationID] ?? 0.0
    }

    func setProgress(_ value: Double, for conversationID: String) {
        progress[conversationID] = max(0.0, min(1.0, value))
    }

    func position(for conversationID: String) -> CGFloat {
        lastPosition[conversationID] ?? 0.0
    }

    func setPosition(_ value: CGFloat, for conversationID: String) {
        lastPosition[conversationID] = value
    }
}

/// Word count and reading time for a message
extension MailMessage {
    var wordCount: Int {
        let text = MIME.plainText(html) + " " + subject
        return text.split(separator: " ").count
    }

    var readingTimeMinutes: Int {
        max(1, wordCount / 200)  // ~200 words per minute
    }

    var readingTimeString: String {
        let mins = readingTimeMinutes
        if mins < 1 { return "< 1 min" }
        if mins == 1 { return "1 min" }
        return "\(mins) min"
    }
}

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
    @State private var revealed = false
    @State private var heavy = false
    @State private var calm = CalmRead.shared
    @ObservedObject private var shortcuts = KeyboardShortcutStore.shared
    private let readingProgress = ReadingProgress.shared
    @State private var scrollProxy: ScrollViewProxy?
    @State private var cachedWordCount = 0
    @State private var viewportHeight: CGFloat = 600
    @State private var contentHeight: CGFloat = 0
    @AppStorage("snoozeNotifyDefault") private var snoozeNotifyDefault = true

    var body: some View {
        let gated = calm.isHard(conversation) && !revealed
        let totalWords = cachedWordCount
        let totalReadingTime = max(1, totalWords / 200)
        let isLongRead = !messages.isEmpty && totalWords >= 350

        VStack(spacing: 0) {
            // Reading progress bar at the top (only for long messages / newsletters)
            if isLongRead {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Rectangle()
                            .fill(Color.secondary.opacity(0.1))
                            .frame(height: 3)
                        Rectangle()
                            .fill(Color.accentColor)
                            .frame(width: geo.size.width * readingProgress.progress(for: conversation.id), height: 3)
                            .animation(.linear(duration: 0.1), value: readingProgress.progress(for: conversation.id))
                    }
                }
                .frame(height: 3)
            }

            ScrollViewReader { proxy in
                ScrollView {
                    // Track scroll position for reading progress
                    GeometryReader { geo in
                        Color.clear
                            .preference(key: ScrollOffsetKey.self, value: -geo.frame(in: .named("scroll")).minY)
                    }
                    .frame(width: 0, height: 0)
                    .onPreferenceChange(ScrollOffsetKey.self) { offset in
                        updateReadingProgress(scrollOffset: offset, totalHeight: contentHeight)
                    }

                    // (7.7) The emails fill the whole column: no boxes, a thin line between them.
                    VStack(alignment: .leading, spacing: 0) {
                        VStack(alignment: .leading, spacing: 12) {
                            header
                            SpamBanner(conversation: conversation)
                            CalmThreadBanner(conversation: conversation, messages: messages)

                            // Reading time indicator (only for long messages)
                            if isLongRead {
                                HStack(spacing: 12) {
                                    Label("\(totalWords.formatted()) words", systemImage: "text.word.spacing")
                                    Label("\(totalReadingTime) min read", systemImage: "clock")
                                    Spacer()
                                    // Show progress percentage
                                    let prog = Int(readingProgress.progress(for: conversation.id) * 100)
                                    if prog > 0 && prog < 100 {
                                        Text("\(prog)% read")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    } else if prog >= 100 {
                                        Label("Read", systemImage: "checkmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.green)
                                    }
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }

                            if loading { ProgressView().frame(maxWidth: .infinity).padding() }
                            if gated && !loading {
                                CalmGate(openCalm: { calmOpen = true }, showOriginal: { revealed = true })
                            } else if heavy && !calm.isHard(conversation) {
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
                        }
                        .padding(.horizontal, MessageCard.inset)
                        .padding(.top, 16)
                        .padding(.bottom, 8)
                        if !(gated && !loading) {
                            ForEach(messages) { m in
                                Divider()
                                MessageCard(message: m,
                                            expanded: expanded.contains(m.id),
                                            registry: registry,
                                            toggle: { if expanded.contains(m.id) { expanded.remove(m.id) } else { expanded.insert(m.id) } },
                                            reply: { all in openWindow(value: ComposeDraft.reply(to: m, all: all, me: m.account, myAccounts: Set(model.accounts.map(\.email)))) },
                                            forward: { forward(m) },
                                            addTodo: { Task { await makeTodo(from: m) } },
                                            toggleUnread: { Task { await toggleUnread(m) } })
                                .id(m.id)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                        contentHeight = h
                    }
                }
                .coordinateSpace(name: "scroll")
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { h in
                    viewportHeight = max(1, h)
                }
                // A plain page, the same white as the emails themselves in light mode, so nothing looks boxed in.
                .background(Color(nsColor: .textBackgroundColor))
                .onAppear {
                    scrollProxy = proxy
                    // Restore scroll position
                    let savedPos = readingProgress.position(for: conversation.id)
                    if savedPos > 0 {
                        // We'll scroll after the view is laid out
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            proxy.scrollTo(findMessageAtPosition(savedPos, messages: messages), anchor: .top)
                        }
                    }
                }
                .onDisappear {
                    // Save scroll position (approximate)
                    // We'd need a ScrollView offset observer for precise tracking
                }
            }
        }
        .task {
            title = conversation.title
            messages = await model.loadMessages(conversation)
            cachedWordCount = messages.reduce(0) { $0 + $1.wordCount }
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

    /// The newest sender who isn't you (for Block / Always allow).
    private var sender: String { conversation.threads.map(\.fromAddress).first { !$0.isEmpty } ?? "" }

    // MARK: - The action row
    //
    // Quiet, borderless hover-tinted actions under the subject, with unified Snooze and a prominent New To-do.
    private var actionRow: some View {
        HStack(spacing: 4) {
            PilotQuietActionButton(title: "Complete", icon: "checkmark.circle", tint: .green, showLabel: false) {
                Task { await model.complete(conversation) }
            }
            .pilotTip("Complete: done with this email, it leaves your inbox (Space in the list)")

            PilotQuietActionButton(title: "Archive", icon: "archivebox", tint: .blue, showLabel: false) {
                Task { await model.archive(conversation) }
            }
            .pilotTip("Archive: out of your inbox, still searchable (E)")

            PilotQuietActionButton(title: "Set Aside", icon: "rectangle.stack", tint: .orange, showLabel: false) {
                Task { await model.setAside(conversation) }
            }
            .pilotTip("Set Aside: park it to deal with later (S)")

            // Unified Snooze / Remind control
            Menu {
                ForEach(QuickTimes.all, id: \.name) { qt in
                    Button(qt.name) { Task { await snoozeUnified(conversation, until: qt.date) } }
                }
                Divider()
                Button("Pick a Date and Time…") { sheet = .snooze }
            } label: {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.82))
                    .padding(.horizontal, 7).padding(.vertical, 5)
            } primaryAction: {
                sheet = .snooze
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .pilotTip("Snooze: leaves your inbox and returns when you choose (R, or 1–9 for days). Hold for quick times.")

            PilotQuietActionButton(title: "Delete", icon: "trash", tint: .red, showLabel: false, role: .destructive) {
                Task { await model.delete(conversation) }
            }
            .pilotTip("Delete: moves it to Deleted Items (⌫)")

            moreMenu

            Spacer(minLength: 8)

            // The one coloured button on the page.
            Button {
                if let last = messages.last { Task { await makeTodo(from: last) } }
            } label: {
                Label("New To-do", systemImage: "plus.circle.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(messages.isEmpty)
            .pilotTip("Make a to-do from the newest email in this conversation (N)")
        }
        .background {
            // Live-updating customizable conversation shortcuts (Settings → Keyboard)
            Group {
                Button("") { printAll() }
                    .customKeyboardShortcut("print", store: shortcuts)
                    .disabled(messages.isEmpty)
                Button("") {
                    if let m = messages.last { openWindow(value: ComposeDraft.reply(to: m, all: false, me: m.account, myAccounts: Set(model.accounts.map(\.email)))) }
                }
                    .customKeyboardShortcut("reply", store: shortcuts)
                    .disabled(messages.isEmpty)
                Button("") {
                    if let m = messages.last { openWindow(value: ComposeDraft.reply(to: m, all: true, me: m.account, myAccounts: Set(model.accounts.map(\.email)))) }
                }
                    .customKeyboardShortcut("replyAll", store: shortcuts)
                    .disabled(messages.isEmpty)
                Button("") {
                    if let m = messages.last { forward(m) }
                }
                    .customKeyboardShortcut("forward", store: shortcuts)
                    .disabled(messages.isEmpty)
                Button("") { Task { await model.archive(conversation) } }
                    .customKeyboardShortcut("archive", store: shortcuts)
                Button("") { Task { await model.delete(conversation) } }
                    .customKeyboardShortcut("delete", store: shortcuts)
                Button("") { Task { await model.setUnread(conversation, !conversation.unread) } }
                    .customKeyboardShortcut("markUnread", store: shortcuts)
                Button("") { Task { await model.moveToInbox(conversation) } }
                    .customKeyboardShortcut("moveToInbox", store: shortcuts)
                Button("") { sheet = .snooze }
                    .customKeyboardShortcut("snooze", store: shortcuts)
                Button("") { MuteStore.shared.confirmMute(conversation, model: model) }
                    .customKeyboardShortcut("mute", store: shortcuts)
            }
            .opacity(0)
            .allowsHitTesting(false)
            .disabled(model.commandBarOpen)
        }
    }

    /// Everything you need now and then. The letter after each is its single-key shortcut.
    private var moreMenu: some View {
        Menu {
            Button { calmOpen = true } label: { Label("Calm View", systemImage: "leaf") }
                .disabled(messages.isEmpty)
            Divider()
            Button { sheet = .project } label: { Label("Add to Project…   L", systemImage: "folder.badge.plus") }
            Button { sheet = .tags } label: { Label("Tags…   T", systemImage: "tag") }
            Button { sheet = .folder } label: { Label("Move to Folder…   F", systemImage: "folder") }
            Divider()
            Button { Task { await model.setUnread(conversation, true) } } label: { Label("Mark as Unread   U", systemImage: "envelope.badge") }
            Button { Task { await model.moveToInbox(conversation) } } label: { Label("Move to Inbox   I", systemImage: "tray") }
            Divider()
            Button { Task { await model.spam(conversation) } } label: { Label("Report Spam   !", systemImage: "xmark.octagon") }
            Menu {
                SenderRuleItems(sender: sender)
            } label: { Label("Block or Allow Sender", systemImage: "hand.raised") }
                .disabled(sender.isEmpty)
            Button { MuteStore.shared.confirmMute(conversation, model: model) } label: { Label("Mute Conversation…   M", systemImage: "bell.slash") }
            Divider()
            Button { printAll() } label: { Label("Print…   ⌘P", systemImage: "printer") }
                .disabled(messages.isEmpty)
            Button { printAll(toPDF: true) } label: { Label("Save as PDF…", systemImage: "doc") }
                .disabled(messages.isEmpty)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.primary.opacity(0.82))
                .padding(.horizontal, 7).padding(.vertical, 5)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .pilotTip("More: projects, tags, folders, unread, spam, block, mute, print")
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
            }
            Text("\(conversation.messageCount) message\(conversation.messageCount == 1 ? "" : "s") · \(conversation.participants.joined(separator: ", "))")
                .font(.callout).foregroundStyle(.secondary)
            actionRow                       // (8.0) the one row of buttons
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

    /// Find the message ID at a given scroll position (approximate)
    private func findMessageAtPosition(_ position: CGFloat, messages: [MailMessage]) -> String? {
        // Rough estimate: each message ~200pt + header
        let avgMessageHeight: CGFloat = 200
        let headerHeight: CGFloat = 300
        let index = Int((position - headerHeight) / avgMessageHeight)
        if index >= 0 && index < messages.count {
            return messages[index].id
        }
        return messages.first?.id
    }

    /// Calculate reading progress based on scroll offset and measured viewport/content heights.
    private func updateReadingProgress(scrollOffset: CGFloat, totalHeight: CGFloat) {
        let scrollable = totalHeight - viewportHeight
        let progress: Double
        if scrollable <= 20 {
            progress = messages.isEmpty ? 0.0 : 1.0
        } else {
            progress = max(0.0, min(1.0, Double(scrollOffset / scrollable)))
        }
        readingProgress.setProgress(progress, for: conversation.id)
        readingProgress.setPosition(max(0, scrollOffset), for: conversation.id)
    }

    /// Marks one message unread (or read again). The rest of the conversation is left alone.
    private func toggleUnread(_ m: MailMessage) async {
        let newValue = !m.unread
        if let i = messages.firstIndex(where: { $0.id == m.id }) { messages[i].unread = newValue }
        if newValue { expanded.remove(m.id) }   // collapse it, like Mail does
        await model.setMessageUnread(m, in: conversation, unread: newValue)
    }

    /// Writes a suggested to-do from the message (or from what you highlighted in it), then lets you edit it.
    /// (5.3) The notes are written too, while the window is open: what it's about, what they need from you,
    /// by when, and the details worth keeping, so the to-do still makes sense weeks later.
    /// (7.0) Forward with the attachments: they're downloaded first, then the new email opens with them.
    private func forward(_ m: MailMessage) {
        let d = ComposeDraft.forward(m, me: m.account)
        guard !m.attachments.isEmpty else { openWindow(value: d); return }
        Task {
            let files = await model.outgoingAttachments(of: m)
            if !files.isEmpty { Outgoing.shared.returnedAttachments[d.id] = files }
            openWindow(value: d)
        }
    }

    private func makeTodo(from m: MailMessage) async {
        let highlighted = await registry.selectedText(in: m.id).trimmingCharacters(in: .whitespacesAndNewlines)
        var draft = TodoDraft(title: "Writing a suggestion…", conversation: conversation, message: m)
        draft.writing = true
        let autoNotes = UserDefaults.standard.object(forKey: "autoEmailNotes") as? Bool ?? true
        draft.writingNotes = autoNotes
        if !highlighted.isEmpty { draft.notes = "From the email: “\(highlighted.prefix(500))”" }
        todoDraft = draft
        let text = highlighted.isEmpty ? MIME.plainText(m.html) : highlighted
        async let notes = Self.emailNotes(for: m, on: autoNotes)
        let suggestion = await TaskWriter.suggest(text: text, subject: m.subject, sender: m.fromName, highlighted: !highlighted.isEmpty)
        if todoDraft?.id == draft.id {
            todoDraft?.title = suggestion
            todoDraft?.writing = false
        }
        let block = await notes
        if todoDraft?.id == draft.id {
            todoDraft?.emailNotes = block ?? ""
            todoDraft?.writingNotes = false
        }
    }

    /// Prints every message in the conversation, or saves them as a PDF.
    private func printAll(toPDF: Bool = false) {
        let list = messages
        Task { await MailPrinter.print(list, title: conversation.title, model: model, toPDF: toPDF) }
    }

    /// Unified snooze: notifies & marks unread on return when `snoozeNotifyDefault` is on, or hides quietly when off.
    private func snoozeUnified(_ conversation: Conversation, until: Date) async {
        if snoozeNotifyDefault {
            await model.remind(conversation, at: until)
        } else {
            SnoozeManager.shared.snooze(conversation, until: until)
        }
    }

    private static func emailNotes(for m: MailMessage, on: Bool) async -> String? {
        guard on else { return nil }
        return await EmailNotes.block(for: m, task: "")
    }
}

// MARK: - One message

struct MessageCard: View {
    /// (7.7) How far the words sit from the column's edges (the header, the sender and the email's text).
    static let inset: CGFloat = 20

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
    @State private var loadedOnce = false
    /// (5.4) Just the words, or the email as it was designed (Settings → Privacy sets which one you start with).
    @State private var plain = UserDefaults.standard.bool(forKey: "plainTextView")
    @State private var pictures = RemoteContent.shared
    private var allowRemote: Bool { !plain && (loadedOnce || pictures.reason(for: message) != nil) }
    @State private var inlineData: [String: Data] = [:]
    @State private var newEvent: EventPrefill?           // (7.1) Make Event

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Sender header row with inline Reply / Reply All / Forward / ⋯ controls on the right when expanded.
            HStack(alignment: .top, spacing: 10) {
                Circle().fill(model.accountColor(message.account)).frame(width: 28, height: 28)
                    .overlay(Text(String(message.fromName.prefix(1)).uppercased()).font(.caption.bold()).foregroundStyle(.white))
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        if message.unread {
                            Circle().fill(Color.accentColor).frame(width: 7, height: 7).pilotTip("Unread")
                        }
                        Text(message.fromName).fontWeight(message.unread ? .bold : .semibold)
                        if expanded { SenderAddress(message: message) }
                        Spacer(minLength: 6)
                        Text(message.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                        if expanded {
                            inlineMessageActions
                        }
                    }
                    if expanded {
                        Text("To: \(message.to)\(message.cc.isEmpty ? "" : "  Cc: \(message.cc)")")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    } else {
                        Text(message.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, Self.inset)
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(named: expanded ? "Collapse" : "Expand", toggle)
            .contextMenu {
                Button(message.unread ? "Mark This Message as Read" : "Mark This Message as Unread", action: toggleUnread)
                ShowAllFromItem(address: MIME.address(message.from), name: message.fromName)    // (7.7)
                Divider()
                Button("Copy Sender's Address") { SenderAddress.copy(MIME.address(message.from)) }
                Button("Print This Message…") { printThis() }
                Button("Make Event from This Email…") { newEvent = EventPrefill.from(message) }
                Button("Send to PilotMap…") {
                    PilotMapBridge.shared.sendEmailToPilotMap(
                        conversationKey: "\(message.account)|\(message.threadID)",
                        account: message.account,
                        subject: message.subject,
                        fromName: message.fromName,
                        fromAddress: MIME.address(message.from),
                        messageIDHeader: message.messageIDHeader.isEmpty ? nil : message.messageIDHeader
                    )
                }
            }

            if expanded {
                // (5.4) Pictures: load for this email, always from this sender or website, or not at all.
                let conferences = ConferenceDetector.detect(message: message)
                let noteChecklist = SelfNoteRules.isNoteMessage(message, myAccounts: Set(model.accounts.map(\.email)))
                    ? NoteChecklistParser.extract(html: message.html)
                    : []
                Group {
                    if !plain { RemoteImageBar(message: message, loadedOnce: $loadedOnce) }
                    LinkWarningBanner(message: message)
                    if message.mayBeInvitation { InvitationCard(message: message) }      // (7.1) Yes / Maybe / No
                    if !conferences.isEmpty { ConferenceInfoCard(items: conferences) }
                    if !noteChecklist.isEmpty {
                        NoteChecklistCard(messageKey: NoteChecklistStore.shared.key(for: message), items: noteChecklist)
                    }
                }
                .padding(.horizontal, Self.inset)
                // (7.7) The email itself runs edge to edge; its words line up with the sender above
                // (the same inset is built into the page, in MessageWebView).
                MessageWebView(messageID: message.id, html: message.html, allowRemote: allowRemote,
                               inline: inlineData,
                               highlight: model.searchResults == nil ? [] : model.highlightTerms,
                               sender: message.from,
                               plain: plain,
                               height: $height, registry: registry)
                    .frame(height: height)
                    .task(id: message.id) { await LinkGuard.shared.scan(message) }   // (5.2) scam-link check

                if !message.attachments.isEmpty {
                    // (7.0) Click to preview, drag out to save, right-click for more.
                    WrapLayout(spacing: 6) {
                        ForEach(message.attachments) { a in AttachmentChip(attachment: a, account: message.account) }
                    }
                    .padding(.horizontal, Self.inset)
                }
            }
        }
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sheet(item: $newEvent) { EventEditor(event: nil, prefill: $0) }      // (7.1)
        .task(id: expanded) {
            if expanded && !message.inline.isEmpty && inlineData.isEmpty {
                inlineData = await model.loadInlineImages(message)
            }
        }
    }

    /// Compact inline actions on the right side of the sender header row.
    private var inlineMessageActions: some View {
        HStack(spacing: 2) {
            PilotQuietActionButton(title: "Reply", icon: "arrowshape.turn.up.left", tint: .accentColor, showLabel: false) {
                reply(false)
            }
            .pilotTip("Reply to \(message.fromName)")
            PilotQuietActionButton(title: "Reply All", icon: "arrowshape.turn.up.left.2", tint: .accentColor, showLabel: false) {
                reply(true)
            }
            .pilotTip("Reply to everyone on this email")
            PilotQuietActionButton(title: "Forward", icon: "arrowshape.turn.up.right", tint: .accentColor, showLabel: false) {
                forward()
            }
            .pilotTip("Forward this email to someone else")
            Menu {
                Button(action: addTodo) { Label("Add to-do from this email", systemImage: "checklist.checked") }
                Button { newEvent = EventPrefill.from(message) } label: { Label("Make Event from This Email…", systemImage: "calendar.badge.plus") }
                Button {
                    PilotMapBridge.shared.sendEmailToPilotMap(
                        conversationKey: "\(message.account)|\(message.threadID)",
                        account: message.account,
                        subject: message.subject,
                        fromName: message.fromName,
                        fromAddress: MIME.address(message.from),
                        messageIDHeader: message.messageIDHeader.isEmpty ? nil : message.messageIDHeader
                    )
                } label: { Label("Send to PilotMap…", systemImage: "point.3.connected.trianglepath.dotted") }
                Divider()
                Button(action: toggleUnread) {
                    Label(message.unread ? "Mark Message as Read" : "Mark Message as Unread",
                          systemImage: message.unread ? "envelope.open" : "envelope.badge")
                }
                Button { plain.toggle() } label: {
                    Label(plain ? "Show Original Layout" : "Show Plain Text",
                          systemImage: plain ? "doc.richtext" : "doc.plaintext")
                }
                Divider()
                Button(action: printThis) { Label("Print This Message…", systemImage: "printer") }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4).padding(.vertical, 4)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .pilotTip("More actions for this message")
        }
    }

    private func printThis() {
        let m = message
        Task { await MailPrinter.print([m], title: m.subject, model: model, toPDF: false) }
    }

}

// MARK: - Pickers opened from the action bar / keyboard

struct ActionPickerSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let kind: ActionSheet
    let conversations: [Conversation]
    let onSnooze: ((Conversation, Date) async -> Void)?
    @State private var date = QuickTimes.morning(daysAhead: 1)
    @State private var newName = ""
    @State private var newColor = pilotPalette[0]
    @AppStorage("snoozeNotifyDefault") private var notifyWhenBack = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch kind {
            case .remind, .snooze:
                Label("Snooze", systemImage: "moon.zzz").font(.headline)
                Text(notifyWhenBack
                     ? "Leaves your inbox and returns unread with a notification at this time."
                     : "Quietly hides from your inbox and returns at this time.")
                    .font(.caption).foregroundStyle(.secondary)
                DatePicker("", selection: $date, in: Date()..., displayedComponents: .date)
                    .datePickerStyle(.graphical)
                    .labelsHidden()
                HStack {
                    Label("Time", systemImage: "clock")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    DatePicker("", selection: $date, displayedComponents: .hourAndMinute)
                        .datePickerStyle(.stepperField)
                        .labelsHidden()
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], alignment: .leading) {
                    ForEach(QuickTimes.all, id: \.name) { qt in
                        Button(qt.name) { applySnooze(qt.date) }.controlSize(.small)
                    }
                }
                Toggle("Notify & mark unread when it returns", isOn: $notifyWhenBack)
                    .toggleStyle(.checkbox)
                    .font(.callout)
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }
                    Button("Snooze") { applySnooze(date) }.buttonStyle(.borderedProminent)
                }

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

    private func applySnooze(_ d: Date) {
        if notifyWhenBack {
            Task { for c in conversations { await model.remind(c, at: d) } }
        } else {
            Task { for c in conversations { await onSnooze?(c, d) } }
        }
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

// MARK: - Self-Note Interactive Checklist Card (macOS)

struct NoteChecklistCard: View {
    let messageKey: String
    let items: [NoteChecklistItem]
    @State private var store = NoteChecklistStore.shared

    private var visibleItems: [NoteChecklistItem] {
        items.filter { !store.isCleared($0, in: messageKey) }
    }
    private var checkedCount: Int { store.checkedVisibleCount(in: messageKey, allItems: items) }
    private var clearedCount: Int { store.clearedCount(in: messageKey, allItems: items) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label("Checklist", systemImage: "checklist")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                if clearedCount > 0 {
                    Button("Restore \(clearedCount) cleared") {
                        withPilotAnimation { store.restoreCleared(in: messageKey) }
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if visibleItems.isEmpty {
                Text("All items cleared.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(visibleItems) { item in
                        let checked = store.isChecked(item, in: messageKey)
                        Button {
                            withPilotAnimation { store.toggle(item, in: messageKey, allItems: items) }
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                                Text(item.text)
                                    .font(.callout)
                                    .strikethrough(checked, color: .secondary)
                                    .foregroundStyle(checked ? .secondary : .primary)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if checkedCount > 0 {
                Divider()
                HStack {
                    Spacer()
                    Button {
                        withPilotAnimation { store.clearChecked(in: messageKey, allItems: items) }
                    } label: {
                        Label("Clear \(checkedCount) Checked \(checkedCount == 1 ? "Item" : "Items")", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(12)
        .background(Color.accentColor.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.18)))
    }
}

// MARK: - Conference Links & Passcodes Card (macOS)

struct ConferenceInfoCard: View {
    let items: [ConferenceInfo]
    @State private var copiedField: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(items) { info in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: info.platform.icon)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                        Text(info.platform.rawValue)
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 8)
                        Button {
                            copy(info.joinURL.absoluteString, id: "link|\(info.id)")
                        } label: {
                            Label(copiedField == "link|\(info.id)" ? "Copied" : "Copy Link",
                                  systemImage: copiedField == "link|\(info.id)" ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            NSWorkspace.shared.open(info.joinURL)
                        } label: {
                            Label("Join", systemImage: "arrow.up.right")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    Text(info.joinURL.absoluteString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    if info.meetingID != nil || info.passcode != nil || info.pin != nil || info.dialIn != nil {
                        VStack(alignment: .leading, spacing: 4) {
                            if let id = info.meetingID {
                                copyableRow(label: "Meeting ID", value: id, fieldID: "id|\(info.id)")
                            }
                            if let pw = info.passcode {
                                copyableRow(label: "Passcode", value: pw, fieldID: "pw|\(info.id)")
                            }
                            if let pin = info.pin {
                                copyableRow(label: "PIN", value: pin, fieldID: "pin|\(info.id)")
                            }
                            if let dial = info.dialIn {
                                copyableRow(label: "Dial-in", value: dial, fieldID: "dial|\(info.id)")
                            }
                        }
                        .padding(.top, 2)
                    }

                    if let extraURL = info.extraURL {
                        Button {
                            NSWorkspace.shared.open(extraURL)
                        } label: {
                            Label(info.extraURLLabel ?? "Dial-in details", systemImage: "phone")
                                .font(.caption)
                        }
                        .buttonStyle(.link)
                    }
                }
                .padding(12)
                .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.22)))
            }
        }
    }

    private func copyableRow(label: String, value: String, fieldID: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            Spacer(minLength: 4)
            Button {
                copy(value, id: fieldID)
            } label: {
                Image(systemName: copiedField == fieldID ? "checkmark" : "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(copiedField == fieldID ? Color.green : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help("Copy \(label)")
        }
    }

    private func copy(_ value: String, id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copiedField = id
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedField == id { copiedField = nil }
        }
    }
}
