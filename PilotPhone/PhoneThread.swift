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
    @State private var moving = false               // (4.0)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(thread.subject)
                    .font(.title3.bold())
                    .padding(.horizontal)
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
                Spacer()
                Button(role: .destructive) { model.trash(thread); dismiss() } label: { Label("Delete", systemImage: "trash") }
                Spacer()
                // (2.0) Tap to reply to the latest email from someone else; hold for Reply All and Forward.
                Menu {
                    if let m = replyTarget {
                        Button { model.compose(.reply(to: m, all: false, me: thread.account)) } label: {
                            Label("Reply", systemImage: "arrowshape.turn.up.left")
                        }
                        if PhoneDraft.canReplyAll(m, me: thread.account) {
                            Button { model.compose(.reply(to: m, all: true, me: thread.account)) } label: {
                                Label("Reply All", systemImage: "arrowshape.turn.up.left.2")
                            }
                        }
                        Button { model.compose(.forward(m, me: thread.account), forwarding: m) } label: {
                            Label("Forward", systemImage: "arrowshape.turn.up.right")
                        }
                    }
                } label: {
                    Label("Reply", systemImage: "arrowshape.turn.up.left")
                } primaryAction: {
                    if let m = replyTarget { model.compose(.reply(to: m, all: false, me: thread.account)) }
                }
                .disabled(replyTarget == nil)
                Spacer()
                Menu {
                    // (4.0) File it, or bring it back.
                    Button { moving = true } label: { Label("Move to…", systemImage: "folder") }
                    if !thread.labelIDs.contains("INBOX") {
                        Button { model.moveToInbox(thread); dismiss() } label: { Label("Move to Inbox", systemImage: "tray.and.arrow.down") }
                    }
                    // (3.0) A to-do for this email, which shows on your Mac too.
                    Button { makingTodo = .new(.from(thread)) } label: { Label("Make a To-do", systemImage: "checklist") }
                    Button { model.setUnread(thread, true); dismiss() } label: { Label("Mark Unread", systemImage: "envelope.badge") }
                    Link(destination: webURL) { Label("Open on the Web", systemImage: "safari") }
                } label: {
                    Label("More", systemImage: "ellipsis.circle")
                }
            }
        }
        .toolbar(.hidden, for: .tabBar)               // (3.0) more room to read; the tabs come back on the way out
        .sheet(item: $makingTodo) { PhoneTodoEditor(edit: $0) }
        .sheet(isPresented: $moving) { PhoneMoveSheet(thread: thread) { dismiss() } }      // (4.0)
        .task { await load() }
        .onChange(of: model.sentCount) { _, _ in
            // Your reply has gone: show it in the conversation.
            Task { await load(again: true) }
        }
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
                PhoneMessageWebView(html: message.html, inline: message.inlineData, allowRemote: showPictures, height: $height)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                if !showPictures && Self.hasRemotePictures(message.html) {
                    Button { showPictures = true } label: { Label("Show Pictures", systemImage: "photo") }
                        .font(.caption)
                        .buttonStyle(.bordered)
                }
                if !message.attachments.isEmpty { attachments }
                // (2.0) Answer this email in particular.
                HStack(spacing: 8) {
                    Button { reply(.reply) } label: { Label("Reply", systemImage: "arrowshape.turn.up.left") }
                    if PhoneDraft.canReplyAll(message, me: me) {
                        Button { reply(.replyAll) } label: { Label("Reply All", systemImage: "arrowshape.turn.up.left.2") }
                    }
                    Button { reply(.forward) } label: { Label("Forward", systemImage: "arrowshape.turn.up.right") }
                }
                .font(.caption)
                .buttonStyle(.bordered)
                .labelStyle(.titleAndIcon)
            }
        }
        .padding(12)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal)
        .quickLookPreview($preview)
    }

    /// The account this conversation is in: replies go from it.
    private var me: String { message.account }

    private func reply(_ kind: ReplyKind) {
        switch kind {
        case .reply: model.compose(.reply(to: message, all: false, me: me))
        case .replyAll: model.compose(.reply(to: message, all: true, me: me))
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
    @Binding var height: CGFloat

    /// One private (never saved) store shared by every email.
    @MainActor static let store = WKWebsiteDataStore.nonPersistent()

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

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
        body = body.replacingOccurrences(of: "<meta[^>]*charset[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        for (cid, data) in inline {
            body = body.replacingOccurrences(of: "cid:\(cid)", with: "data:image/png;base64,\(data.base64EncodedString())")
        }
        let remote = allowRemote ? " https: http:" : ""
        let csp = "default-src 'none'; img-src data:\(remote); style-src 'unsafe-inline'\(remote); font-src data:\(remote); form-action 'none'; frame-src 'none'; media-src 'none'; object-src 'none'"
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

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var height: Binding<CGFloat>
        weak var webView: WKWebView?
        var signature = ""
        var alive = true

        init(height: Binding<CGFloat>) { self.height = height }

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
                _ = await UIApplication.shared.open(url)  // in Safari (or the app that handles it)
                return .cancel
            }
            let scheme = action.request.url?.scheme ?? "about"
            return scheme == "about" && action.targetFrame?.isMainFrame == true ? .allow : .cancel
        }
    }
}
