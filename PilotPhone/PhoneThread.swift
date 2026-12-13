import SwiftUI
import UIKit
import WebKit
import QuickLook

// MARK: - Reading a conversation (iPhone 1.0)
//
// Unread emails and the newest one open; older ones show one line (tap to open).
// The same privacy as on the Mac: the email's own scripts never run, pictures from the internet stay blocked
// until you tap Show Pictures (that stops tracking pixels), nothing is stored, and links open in Safari.
// (2.0) Reply, Reply All and Forward: at the bottom (tap Reply, hold for the others), and under each open email.
// (4.0) More (⋯) → Move to… files it in a folder; Move to Inbox brings it back.

struct PhoneThreadView: View {
    @Environment(PhoneModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let thread: MailThread
    @State private var messages: [MailMessage] = []
    @State private var expanded: Set<String> = []
    @State private var loading = true
    @State private var failed: String?
    @State private var makingTodo: TodoEdit?        // (3.0)
    @State private var makingEvent: PhoneEventEdit? // Calendar from email
    @State private var moving = false               // (4.0)
    @State private var showSnoozePicker = false
    @State private var snoozeDate = Date().addingTimeInterval(3600)
    @State private var linkGuard = PhoneLinkGuard.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(thread.subject)
                    .font(.title3.bold())
                    .padding(.horizontal)
                PhoneSpamBanner(thread: thread) { dismiss() }
                if let wait = PhoneCalm.shared.waitInfo(for: thread.id) {
                    waitingBanner(wait)
                }
                if loading && messages.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding()
                }
                if let failed {
                    Text(failed).font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                }
                ForEach(messages) { m in
                    PhoneMessageCard(message: m, isOpen: expanded.contains(m.id)) {
                        withAnimation {
                            if expanded.contains(m.id) { expanded.remove(m.id) } else { expanded.insert(m.id) }
                        }
                    }
                }
            }
            .padding(.vertical)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .bottomBar) {
                Button { model.archive(thread); dismiss() } label: { Label("Archive", systemImage: "archivebox") }
                    .keyboardShortcut("e", modifiers: [])
                Spacer()
                Button(role: .destructive) { model.trash(thread); dismiss() } label: { Label("Delete", systemImage: "trash") }
                    .keyboardShortcut(.delete, modifiers: .command)
                Spacer()
                // (2.0) Tap to reply to the latest email from someone else; hold for Reply All and Forward.
                Menu {
                    if let m = replyTarget {
                        let myAccts = Set(model.accounts.map(\.email))
                        Button { model.compose(.reply(to: m, all: false, me: thread.account, myAccounts: myAccts)) } label: {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                        }
                        .keyboardShortcut("r", modifiers: .command)
                        if PhoneDraft.canReplyAll(m, me: thread.account, myAccounts: myAccts) {
                            Button { model.compose(.reply(to: m, all: true, me: thread.account, myAccounts: myAccts)) } label: {
                                Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                            }
                            .keyboardShortcut("r", modifiers: [.command, .shift])
                        }
                        Button { model.compose(.forward(m, me: thread.account), forwarding: m) } label: {
                            Label("Forward", systemImage: "arrowshape.turn.up.right")
                        }
                        .keyboardShortcut("f", modifiers: [.command, .shift])
                    }
                } label: {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                } primaryAction: {
                    if let m = replyTarget { model.compose(.reply(to: m, all: false, me: thread.account, myAccounts: Set(model.accounts.map(\.email)))) }
                }
                .disabled(replyTarget == nil)
                Spacer()
                Menu {
                    Button { model.complete(thread); dismiss() } label: { Label("Complete", systemImage: "checkmark.circle") }
                    Button { model.setAside(thread); dismiss() } label: { Label("Set Aside", systemImage: "rectangle.stack") }
                    Button { moving = true } label: { Label("Move to…", systemImage: "folder") }
                    if !thread.labelIDs.contains("INBOX") {
                        Button { model.moveToInbox(thread); dismiss() } label: { Label("Move to Inbox", systemImage: "tray.and.arrow.down") }
                    }
                    Divider()
                    Button { makingTodo = .new(.from(thread)) } label: { Label("Make a To-do", systemImage: "checklist") }
                        .keyboardShortcut("t", modifiers: .command)
                    if let m = replyTarget,
                       !model.accounts.allSatisfy(\.isIMAP) || (PhoneAppleCalendar.shared.enabled && PhoneAppleCalendar.shared.hasAccess) {
                        Button {
                            let pre = EventPrefill.from(m)
                            makingEvent = PhoneEventEdit(event: nil, day: pre.start, prefill: pre)
                        } label: { Label("Make Event", systemImage: "calendar.badge.plus") }
                    }
                    if PhoneCalm.shared.isTracking(thread.id) {
                        Button { PhoneCalm.shared.stopWaiting(thread.id) } label: { Label("Stop Waiting for Reply", systemImage: "hourglass.badge.minus") }
                    } else {
                        Button { PhoneCalm.shared.track(thread) } label: { Label("Wait for Reply", systemImage: "hourglass") }
                    }
                    Button { model.setUnread(thread, true); dismiss() } label: { Label("Mark Unread", systemImage: "envelope.badge") }
                    Divider()
                    // Snooze: hides the conversation until a chosen time.
                    Menu {
                        ForEach(SnoozeOption.allCases) { opt in
                            if let d = opt.date() {
                                Button(opt.label) { PhoneSnooze.shared.snooze(thread, until: d); dismiss() }
                            } else {
                                Divider()
                                Button(opt.label) { showSnoozePicker = true }
                            }
                        }
                    } label: {
                        Label("Snooze", systemImage: "moon.zzz")
                    }
                    if PhoneSpamFilter.shared.isSuspect(thread) {
                        Button { PhoneSpamFilter.shared.notSpam(thread) } label: { Label("Not Spam (Teach Filter)", systemImage: "checkmark.shield") }
                    }
                    Button(role: .destructive) { model.spam(thread); dismiss() } label: { Label("Report Spam", systemImage: "exclamationmark.octagon") }
                    Link(destination: webURL) { Label("Open on the Web", systemImage: "safari") }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .toolbar(.hidden, for: .tabBar)               // (3.0) more room to read; the tabs come back on the way out
        .sheet(item: $makingTodo) { PhoneTodoEditor(edit: $0) }
        .sheet(item: $makingEvent) { PhoneEventEditor(edit: $0) }
        .sheet(isPresented: $moving) { PhoneMoveSheet(thread: thread) { dismiss() } }      // (4.0)
        .sheet(isPresented: $showSnoozePicker) { PhoneSnoozePicker(date: $snoozeDate, onSnooze: { date in
            PhoneSnooze.shared.snooze(thread, until: date); dismiss()
        }) }
        .alert(
            linkGuard.pendingAlert?.finding.risk == .danger ? "This link might be a scam" : "Check this link before opening",
            isPresented: Binding(get: { linkGuard.pendingAlert != nil }, set: { if !$0 { linkGuard.pendingAlert = nil } }),
            presenting: linkGuard.pendingAlert
        ) { alert in
            if alert.finding.risk == .danger {
                Button("Don't Open", role: .cancel) { linkGuard.pendingAlert = nil }
                Button("Open Anyway", role: .destructive) { linkGuard.confirmOpen(alert) }
            } else {
                Button("Open Link") { linkGuard.confirmOpen(alert) }
                Button("Cancel", role: .cancel) { linkGuard.pendingAlert = nil }
            }
        } message: { alert in
            Text("\(alert.finding.reason)\n\nDestination: \(alert.finding.host)")
        }
        .task { await load() }
        .onChange(of: model.sentCount) { _, _ in
            // Your reply has gone: show it in the conversation.
            Task { await load(again: true) }
        }
    }

    /// Waiting On status banner with Nudge and Stop Waiting actions.
    private func waitingBanner(_ wait: PhoneWaitInfo) -> some View {
        HStack(spacing: 8) {
            Image(systemName: wait.repliedAt != nil ? "checkmark.bubble.fill" : "hourglass")
                .foregroundStyle(wait.repliedAt != nil ? .green : (wait.isOverdue ? .orange : .secondary))
            VStack(alignment: .leading, spacing: 2) {
                if let r = wait.repliedAt {
                    Text("\(wait.repliedBy ?? "They") replied \(r.formatted(.relative(presentation: .named)))")
                        .font(.caption.weight(.medium))
                } else {
                    Text("Waiting for a reply (\(wait.daysWaiting == 0 ? "today" : "\(wait.daysWaiting)d"))")
                        .font(.caption.weight(.medium))
                }
            }
            Spacer(minLength: 4)
            if wait.repliedAt == nil, let target = messages.last {
                Button("Nudge") {
                    var nudge = PhoneDraft.reply(to: target, all: PhoneDraft.canReplyAll(target, me: thread.account), me: thread.account)
                    nudge.body = "Hi, just checking in on this when you have a moment."
                    model.compose(nudge)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
            Button("Done") { PhoneCalm.shared.stopWaiting(thread.id) }
                .buttonStyle(.bordered)
                .controlSize(.mini)
        }
        .padding(10)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal)
    }

    /// The email a Reply answers: the latest one from someone else (or your own, if it's all you).
    private var replyTarget: MailMessage? {
        messages.last { MIME.address($0.from).lowercased() != thread.account.lowercased() } ?? messages.last
    }

    /// Gmail's own page for this conversation, or iCloud Mail on the web.
    private var webURL: URL {
        let a = model.accounts.first { $0.email == thread.account }
        if let a, a.isIMAP { return a.webMailURL }
        return thread.webURL
    }

    private func load(again: Bool = false) async {
        guard messages.isEmpty || again else { return }
        loading = true
        do {
            var list = try await model.messages(thread)
            let known = Set(messages.map(\.id))
            messages = list
            if again {
                // Open the new ones (your reply), keep the rest as they were.
                for m in list where !known.contains(m.id) { expanded.insert(m.id) }
            } else {
                expanded = Set(list.filter(\.unread).map(\.id))
            }
            if let last = list.last { expanded.insert(last.id) }
            if thread.unread || list.contains(where: \.unread) { model.setUnread(thread, false) }
            // Pictures that came inside the emails.
            var changed = false
            for i in list.indices where !list[i].inline.isEmpty {
                list[i].inlineData = await model.inlineImages(list[i])
                changed = true
            }
            if changed { messages = list }
        } catch {
            failed = "Couldn't open this conversation. \(error.localizedDescription)"
        }
        loading = false
    }
}

/// One email in the conversation.
struct PhoneMessageCard: View {
    @Environment(PhoneModel.self) private var model
    let message: MailMessage
    let isOpen: Bool
    let toggle: () -> Void
    @State private var height: CGFloat = 80
    @State private var showPictures = false
    @State private var preview: URL?
    @State private var downloading: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button(action: toggle) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(message.fromName.isEmpty ? message.from : message.fromName)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Text(isOpen ? "to \(message.to)" : message.snippet)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Text(PhoneThreadRow.when(message.date)).font(.caption).foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(isOpen ? "Closes this email" : "Opens this email")

            if isOpen {
                let conferences = ConferenceDetector.detect(message: message)
                let noteChecklist = SelfNoteRules.isNoteMessage(message, myAccounts: Set(model.accounts.map(\.email)))
                    ? NoteChecklistParser.extract(html: message.html)
                    : []
                if message.mayBeInvitation {
                    PhoneInvitationCard(message: message)
                }
                if !conferences.isEmpty {
                    PhoneConferenceInfoCard(items: conferences)
                }
                if !noteChecklist.isEmpty {
                    PhoneNoteChecklistCard(messageKey: NoteChecklistStore.shared.key(for: message), items: noteChecklist)
                }
                PhoneLinkWarnings(messageID: message.id)
                PhoneMessageWebView(
                    html: message.html,
                    inline: message.inlineData,
                    allowRemote: showPictures,
                    sender: message.from,
                    sentTo: model.sentToAddresses,
                    height: $height
                )
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                if !showPictures && Self.hasRemotePictures(message.html) {
                    Button { showPictures = true } label: { Label("Show Pictures", systemImage: "photo") }
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
                if !message.attachments.isEmpty { attachments }
                // (2.0) Answer this email in particular.
                HStack(spacing: 8) {
                    Button { reply(.reply) } label: {
                        Label("Reply", systemImage: "arrowshape.turn.up.left")
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    if PhoneDraft.canReplyAll(message, me: me, myAccounts: Set(model.accounts.map(\.email))) {
                        Button { reply(.replyAll) } label: {
                            Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                                .padding(.horizontal, 10).padding(.vertical, 6)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                        }
                    }
                    Button { reply(.forward) } label: {
                        Label("Forward", systemImage: "arrowshape.turn.up.right")
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .buttonStyle(.plain)
                .labelStyle(.titleAndIcon)
                .padding(.top, 2)
            }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06)))
        .padding(.horizontal)
        .quickLookPreview($preview)
        .task(id: isOpen ? message.id : "") {
            if isOpen { await PhoneLinkGuard.shared.scan(message) }
        }
    }

    /// The account this conversation is in: replies go from it.
    private var me: String { message.account }

    private func reply(_ kind: ReplyKind) {
        let myAccts = Set(model.accounts.map(\.email))
        switch kind {
        case .reply: model.compose(.reply(to: message, all: false, me: me, myAccounts: myAccts))
        case .replyAll: model.compose(.reply(to: message, all: true, me: me, myAccounts: myAccts))
        case .forward: model.compose(.forward(message, me: me), forwarding: message)
        }
    }

    private var attachments: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(message.attachments) { a in
                Button {
                    downloading = a.id
                    Task {
                        preview = await model.download(a, account: message.account)
                        downloading = nil
                    }
                } label: {
                    HStack {
                        Image(systemName: "paperclip")
                        Text(a.filename.isEmpty ? "Attachment" : a.filename).lineLimit(1)
                        Spacer(minLength: 4)
                        if downloading == a.id {
                            ProgressView()
                        } else {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(a.size), countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(downloading != nil)
            }
        }
    }

    /// Whether the email shows pictures from the internet (blocked until you ask).
    static func hasRemotePictures(_ html: String) -> Bool {
        html.range(of: #"(src|background)\s*=\s*["']?\s*https?:"#, options: [.regularExpression, .caseInsensitive]) != nil
            || html.range(of: #"url\(\s*["']?\s*https?:"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// Shows one email's HTML safely, at its full height (the conversation scrolls, not the email).
struct PhoneMessageWebView: UIViewRepresentable {
    let html: String
    let inline: [String: Data]
    let allowRemote: Bool
    var sender: String = ""
    var sentTo: Set<String> = []
    @Binding var height: CGFloat

    /// One private (never saved) store shared by every email.
    @MainActor static let store = WKWebsiteDataStore.nonPersistent()

    func makeCoordinator() -> Coordinator { Coordinator(height: $height, html: html, sender: sender, sentTo: sentTo) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = Self.store
        config.dataDetectorTypes = [.link, .phoneNumber]
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        wv.scrollView.isScrollEnabled = false
        wv.scrollView.bounces = false
        wv.isOpaque = false
        wv.backgroundColor = .white
        context.coordinator.webView = wv
        load(wv, context.coordinator)
        return wv
    }

    func updateUIView(_ wv: WKWebView, context: Context) {
        context.coordinator.height = $height
        context.coordinator.html = html
        context.coordinator.sender = sender
        context.coordinator.sentTo = sentTo
        if context.coordinator.signature != signature { load(wv, context.coordinator) }
    }

    /// The size comes from the email's measured height, never from asking the web view (avoids a layout loop).
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: WKWebView, context: Context) -> CGSize? {
        let w = proposal.width ?? 320
        return CGSize(width: w.isFinite ? w : 320, height: height)
    }

    static func dismantleUIView(_ wv: WKWebView, coordinator: Coordinator) {
        coordinator.alive = false
        wv.stopLoading()
        wv.navigationDelegate = nil
    }

    private var signature: String { "\(html.hashValue)|\(allowRemote)|\(inline.count)" }

    private func load(_ wv: WKWebView, _ c: Coordinator) {
        c.signature = signature
        wv.load(Data(document.utf8), mimeType: "text/html", characterEncodingName: "utf-8", baseURL: URL(string: "about:blank")!)
    }

    private var document: String {
        var body = html
        body = body.replacingOccurrences(of: "<script[\\s\\S]*?</script>", with: "", options: [.regularExpression, .caseInsensitive])
        body = body.replacingOccurrences(of: "<meta[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        body = body.replacingOccurrences(of: "<base[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        for (cid, data) in inline {
            let mime = Self.sniffImageMIME(data)
            let dataURI = "data:\(mime);base64,\(data.base64EncodedString())"
            let pattern = "cid:" + NSRegularExpression.escapedPattern(for: cid)
            body = body.replacingOccurrences(of: pattern, with: dataURI, options: [.regularExpression, .caseInsensitive])
        }
        let remote = allowRemote ? " https: http:" : ""
        let csp = "default-src 'none'; img-src data:\(remote); style-src 'unsafe-inline'; font-src data:\(remote); form-action 'none'; frame-src 'none'; media-src 'none'; object-src 'none'"
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <style>
        html,body{margin:0;padding:0;background:#fff;color:#1b1b1b;font:16px/1.45 -apple-system,Helvetica,sans-serif;-webkit-text-size-adjust:100%;}
        #pilot-root{padding:8px 10px 10px;overflow-wrap:anywhere;}
        img{max-width:100%;height:auto;}
        blockquote{border-left:3px solid #d0d0d0;margin:6px 0 6px 4px;padding-left:10px;color:#555;}
        pre{white-space:pre-wrap;}
        </style></head><body><div id="pilot-root">\(body)</div></body></html>
        """
    }

    private static func sniffImageMIME(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(12))
        if bytes.count >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF { return "image/jpeg" }
        if bytes.count >= 4 && bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38 { return "image/gif" }
        if bytes.count >= 12 && bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 && bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50 { return "image/webp" }
        return "image/png"
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var height: Binding<CGFloat>
        var html: String
        var sender: String
        var sentTo: Set<String>
        weak var webView: WKWebView?
        var signature = ""
        var alive = true

        init(height: Binding<CGFloat>, html: String, sender: String, sentTo: Set<String>) {
            self.height = height
            self.html = html
            self.sender = sender
            self.sentTo = sentTo
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { [weak self] in
                // Once now, and again as pictures arrive.
                for wait in [0.0, 0.8, 2.5] {
                    if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                    await self?.measure()
                }
            }
        }

        /// Shrinks too-wide emails to fit the screen, then reports the height.
        func measure() async {
            guard alive, let webView else { return }
            let js = """
            var r=document.getElementById('pilot-root'); if(!r) return 0;
            r.style.zoom=1;
            var w=document.documentElement.clientWidth, s=r.scrollWidth, z=1;
            if(s>w+4){ z=w/s; r.style.zoom=z; }
            return Math.ceil(r.scrollHeight*z)+12;
            """
            guard let value = try? await webView.callAsyncJavaScript(js, arguments: [:], in: nil, contentWorld: .defaultClient),
                  let h = (value as? NSNumber)?.doubleValue, h > 0 else { return }
            let new = CGFloat(min(h, 30000)).rounded()
            guard alive, abs(height.wrappedValue - new) > 2 else { return }
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { height.wrappedValue = new }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated, let url = action.request.url {
                PhoneLinkGuard.shared.open(url, html: html, sender: sender, sentTo: sentTo)
                return .cancel
            }
            let scheme = action.request.url?.scheme ?? "about"
            return scheme == "about" && action.targetFrame?.isMainFrame == true ? .allow : .cancel
        }
    }
}

// MARK: - Self-Note Interactive Checklist Card (iOS)

struct PhoneNoteChecklistCard: View {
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
            HStack {
                Label("Checklist", systemImage: "checklist")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                if clearedCount > 0 {
                    Button("Restore \(clearedCount) cleared") {
                        withAnimation { store.restoreCleared(in: messageKey) }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            if visibleItems.isEmpty {
                Text("All items cleared.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(visibleItems) { item in
                        let checked = store.isChecked(item, in: messageKey)
                        Button {
                            withAnimation { store.toggle(item, in: messageKey, allItems: items) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .font(.body)
                                    .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                                Text(item.text)
                                    .font(.subheadline)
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
                Button {
                    withAnimation { store.clearChecked(in: messageKey, allItems: items) }
                } label: {
                    Label("Clear \(checkedCount) Checked \(checkedCount == 1 ? "Item" : "Items")", systemImage: "trash")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.2)))
    }
}

// MARK: - Conference Links & Passcodes Card (iOS)

struct PhoneConferenceInfoCard: View {
    let items: [ConferenceInfo]
    @State private var copiedField: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(items) { info in
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: info.platform.icon)
                            .foregroundStyle(Color.accentColor)
                        Text(info.platform.rawValue)
                            .font(.subheadline.weight(.semibold))
                        Spacer(minLength: 6)
                        Button {
                            copy(info.joinURL.absoluteString, id: "link|\(info.id)")
                        } label: {
                            Label(copiedField == "link|\(info.id)" ? "Copied" : "Copy",
                                  systemImage: copiedField == "link|\(info.id)" ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Link(destination: info.joinURL) {
                            Label("Join", systemImage: "arrow.up.right")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)
                    }

                    Text(info.joinURL.absoluteString)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let id = info.meetingID {
                        copyRow(label: "Meeting ID", value: id, fieldID: "id|\(info.id)")
                    }
                    if let pw = info.passcode {
                        copyRow(label: "Passcode", value: pw, fieldID: "pw|\(info.id)")
                    }
                    if let pin = info.pin {
                        copyRow(label: "PIN", value: pin, fieldID: "pin|\(info.id)")
                    }
                    if let dial = info.dialIn {
                        copyRow(label: "Dial-in", value: dial, fieldID: "dial|\(info.id)")
                    }
                    if let extraURL = info.extraURL {
                        Link(destination: extraURL) {
                            Label(info.extraURLLabel ?? "Dial-in details", systemImage: "phone")
                                .font(.caption)
                        }
                    }
                }
                .padding(10)
                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.22)))
            }
        }
    }

    private func copyRow(label: String, value: String, fieldID: String) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.caption.monospaced())
                .textSelection(.enabled)
            Spacer(minLength: 4)
            Button {
                copy(value, id: fieldID)
            } label: {
                Image(systemName: copiedField == fieldID ? "checkmark" : "doc.on.doc")
                    .font(.caption)
                    .foregroundStyle(copiedField == fieldID ? Color.green : Color.secondary)
            }
            .buttonStyle(.plain)
        }
    }

    private func copy(_ value: String, id: String) {
        UIPasteboard.general.string = value
        copiedField = id
        Task {
            try? await Task.sleep(for: .seconds(2))
            if copiedField == id { copiedField = nil }
        }
    }
}

/// Date picker sheet for snoozing a conversation on iPhone.
struct PhoneSnoozePicker: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var date: Date
    let onSnooze: (Date) -> Void

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Snooze this conversation").font(.headline)
                Text("It leaves your inbox and comes back at the time you choose.").font(.caption).foregroundStyle(.secondary)
                DatePicker("", selection: $date, in: Date()...).datePickerStyle(.graphical).labelsHidden()
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150))], alignment: .leading, spacing: 8) {
                    ForEach(SnoozeOption.allCases) { opt in
                        if let d = opt.date() {
                            Button {
                                date = d; onSnooze(d); dismiss()
                            } label: {
                                Label(opt.label, systemImage: "moon.zzz")
                                    .font(.caption.weight(.medium))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 7)
                                    .background(Color.indigo.opacity(0.10), in: Capsule())
                                    .foregroundStyle(.indigo)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                HStack { Spacer(); Button("Cancel") { dismiss() }; Button("Snooze") { onSnooze(date); dismiss() }.buttonStyle(.borderedProminent).tint(.indigo) }
            }
            .padding(20)
            .navigationTitle("Snooze")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
    }
}
