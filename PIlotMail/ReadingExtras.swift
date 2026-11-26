import SwiftUI
import AppKit
import WebKit
import UniformTypeIdentifiers

// MARK: - The sender's address (5.3)
//
// In an open email, the sender's address shows next to their name. One click on the copy button copies it;
// clicking the address shows who they are, with buttons to write to them, find their mail, and more.

struct SenderAddress: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let message: MailMessage
    @State private var copied = false
    @State private var showDetails = false

    private var address: String { MIME.address(message.from) }

    static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    var body: some View {
        if !address.isEmpty {
            HStack(spacing: 2) {
                Button { showDetails.toggle() } label: {
                    Text(address).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.plain)
                .pilotTip("Who is this? Click for details")
                .popover(isPresented: $showDetails, arrowEdge: .bottom) { details }
                Button {
                    Self.copy(address)
                    copied = true
                    Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(copied ? Color.green : Color.secondary)
                        .frame(width: 16, height: 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pilotTip(copied ? "Copied" : "Copy \(address)")
                .accessibilityLabel("Copy email address")
            }
        }
    }

    private var details: some View {
        let contact = ContactBook.shared.contact(address)
        let domain = SenderRules.domain(of: address) ?? ""
        let vip = CalmMail.shared.isVIPSender(address)
        return VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(message.fromName).font(.headline).textSelection(.enabled)
                Text(address).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                if !message.replyTo.isEmpty && MIME.address(message.replyTo).lowercased() != address.lowercased() {
                    Text("Replies go to: \(MIME.address(message.replyTo))").font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                if let c = contact, c.sent > 0 {
                    Label("You've written to them \(c.sent) time\(c.sent == 1 ? "" : "s")", systemImage: "paperplane")
                } else {
                    Label("You haven't written to them from Pilot Mail", systemImage: "person.crop.circle.badge.questionmark")
                }
                if let c = contact, c.received > 0 {
                    Label("They've written to you \(c.received) time\(c.received == 1 ? "" : "s")", systemImage: "tray.and.arrow.down")
                }
                if let c = contact, c.last > .distantPast {
                    Label("Last email: \(c.last.formatted(date: .abbreviated, time: .omitted))", systemImage: "clock")
                }
                if vip { Label("One of your VIPs", systemImage: "star.fill").foregroundStyle(.yellow) }
                if SenderRules.shared.isBlocked(address) { Label("Blocked", systemImage: "hand.raised.fill").foregroundStyle(.red) }
                if SenderRules.shared.isAllowed(address) { Label("Always allowed", systemImage: "checkmark.shield.fill").foregroundStyle(.green) }
            }
            .font(.caption)
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                Button { Self.copy(address); showDetails = false } label: { Label("Copy Address", systemImage: "doc.on.doc") }
                Button { Self.copy("\(message.fromName) <\(address)>"); showDetails = false } label: {
                    Label("Copy Name and Address", systemImage: "person.text.rectangle")
                }
                Button {
                    var d = ComposeDraft.new(from: message.account)
                    d.to = "\(message.fromName) <\(address)>"
                    openWindow(value: d)
                    showDetails = false
                } label: { Label("Write to Them", systemImage: "square.and.pencil") }
                Button {
                    showDetails = false
                    model.searchText = "from:\(address)"
                    Task { await model.runSearch() }
                } label: { Label("Show All Mail from Them", systemImage: "magnifyingglass") }
                Button { CalmMail.shared.toggleVIPSender(address) } label: {
                    Label(vip ? "Remove from VIPs" : "Make Them a VIP", systemImage: vip ? "star.slash" : "star")
                }
                if !domain.isEmpty {
                    Button { Self.copy(domain); showDetails = false } label: { Label("Copy Their Domain (\(domain))", systemImage: "globe") }
                }
            }
            .buttonStyle(.borderless)
        }
        .padding(14)
        .frame(width: 300, alignment: .leading)
    }
}


// MARK: - Printing and PDFs (5.3)

/// Prints emails (or saves them as a PDF) with a plain header for each: From, To, Cc, Date, Subject.
/// The print window macOS shows also has a "PDF" menu for saving, previewing or sending as a PDF.
@MainActor
final class MailPrinter: NSObject, WKNavigationDelegate {
    private static var active: Set<MailPrinter> = []

    /// Whether remote pictures may load for a message (5.4: the per-sender permissions).
    static func remoteAllowed(_ m: MailMessage) -> Bool { RemoteContent.shared.reason(for: m) != nil }

    private var window: NSWindow?
    private var webView: WKWebView?
    private var title = ""
    private var pdfURL: URL?

    static func print(_ messages: [MailMessage], title: String, model: AppModel, toPDF: Bool) async {
        guard !messages.isEmpty else { return }
        var pdfURL: URL?
        if toPDF {
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.pdf]
            panel.nameFieldStringValue = safeName(title) + ".pdf"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            pdfURL = url
        }
        var inline: [String: [String: Data]] = [:]
        for m in messages where !m.inline.isEmpty { inline[m.id] = await model.loadInlineImages(m) }
        let p = MailPrinter()
        p.title = title
        p.pdfURL = pdfURL
        active.insert(p)
        p.start(html: document(messages, title: title, inline: inline))
    }

    private static func safeName(_ s: String) -> String {
        let t = s.components(separatedBy: CharacterSet(charactersIn: "/\\:?*\"<>|")).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "Email" : String(t.prefix(80))
    }

    private static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    private static func document(_ messages: [MailMessage], title: String, inline: [String: [String: Data]]) -> String {
        let remote = messages.contains { remoteAllowed($0) }
        let r = remote ? " \(RemoteImageCache.scheme): https: http:" : ""
        let csp = "default-src 'none'; img-src data:\(r); style-src 'unsafe-inline'\(r); font-src data:\(r)"
        var parts: [String] = []
        for m in messages {
            var body = remoteAllowed(m) ? RemoteImageCache.rewrite(m.html) : m.html     // pictures from the saved copy
            body = body.replacingOccurrences(of: "<script[\\s\\S]*?</script>", with: "", options: [.regularExpression, .caseInsensitive])
            body = body.replacingOccurrences(of: "<meta[^>]*charset[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
            for (cid, data) in inline[m.id] ?? [:] {
                body = body.replacingOccurrences(of: "cid:\(cid)", with: "data:image/png;base64,\(data.base64EncodedString())")
            }
            var head = "<tr><th>From</th><td>\(esc(m.fromName)) &lt;\(esc(MIME.address(m.from)))&gt;</td></tr>"
            if !m.to.isEmpty { head += "<tr><th>To</th><td>\(esc(m.to))</td></tr>" }
            if !m.cc.isEmpty { head += "<tr><th>Cc</th><td>\(esc(m.cc))</td></tr>" }
            head += "<tr><th>Date</th><td>\(esc(m.date.formatted(date: .complete, time: .shortened)))</td></tr>"
            head += "<tr><th>Subject</th><td>\(esc(m.subject))</td></tr>"
            if !m.attachments.isEmpty {
                head += "<tr><th>Attached</th><td>\(esc(m.attachments.map(\.filename).joined(separator: ", ")))</td></tr>"
            }
            parts.append("<section class=\"msg\"><table class=\"hdr\">\(head)</table><div class=\"body\">\(body)</div></section>")
        }
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <title>\(esc(title))</title>
        <style>
        html,body{margin:0;padding:0;background:#fff;color:#111;font:11pt/1.45 -apple-system,Helvetica,sans-serif;}
        h1{font-size:15pt;margin:0 0 10pt;}
        .msg{margin-bottom:18pt;}
        .msg + .msg{border-top:1px solid #bbb;padding-top:12pt;page-break-before:auto;}
        table.hdr{border-collapse:collapse;margin-bottom:10pt;font-size:9.5pt;}
        table.hdr th{text-align:right;color:#666;font-weight:600;padding:1pt 8pt 1pt 0;vertical-align:top;white-space:nowrap;}
        table.hdr td{padding:1pt 0;}
        .body{overflow-wrap:anywhere;}
        img{max-width:100%;height:auto;}
        blockquote{border-left:3px solid #ccc;margin:6px 0 6px 4px;padding-left:10px;color:#555;}
        pre{white-space:pre-wrap;}
        </style></head><body><h1>\(esc(title))</h1>\(parts.joined())</body></html>
        """
    }

    private func start(html: String) {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = MessageWebView.sharedStore
        config.setURLSchemeHandler(RemoteImageCache.shared, forURLScheme: RemoteImageCache.scheme)
        // A letter-sized page; printing then lays it out across as many pages as it needs.
        let frame = NSRect(x: 0, y: 0, width: 612, height: 792)
        let wv = WKWebView(frame: frame, configuration: config)
        wv.navigationDelegate = self
        // An invisible window to hold it: web views print blank pages when they aren't in one.
        let w = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = wv
        window = w
        webView = wv
        wv.loadHTMLString(html, baseURL: nil)
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        Task { @MainActor in
            // A moment for images to finish drawing.
            try? await Task.sleep(for: .milliseconds(400))
            self.runPrint()
        }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        Task { @MainActor in self.finish() }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.navigationType == .other ? .allow : .cancel
    }

    private func runPrint() {
        guard let wv = webView else { return finish() }
        let info = (NSPrintInfo.shared.copy() as? NSPrintInfo) ?? NSPrintInfo()
        info.horizontalPagination = .fit
        info.verticalPagination = .automatic
        info.isHorizontallyCentered = false
        info.isVerticallyCentered = false
        info.topMargin = 36; info.bottomMargin = 36; info.leftMargin = 40; info.rightMargin = 40
        if let url = pdfURL {
            info.jobDisposition = .save
            info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL.rawValue] = url
        }
        let op = wv.printOperation(with: info)
        op.jobTitle = title
        op.showsPrintPanel = pdfURL == nil
        op.showsProgressPanel = true
        op.view?.frame = wv.bounds
        op.printPanel.options.insert([.showsPaperSize, .showsOrientation, .showsScaling, .showsPreview])
        if let host = NSApp.keyWindow ?? NSApp.mainWindow {
            op.runModal(for: host, delegate: self, didRun: #selector(printDone(_:success:contextInfo:)), contextInfo: nil)
        } else {
            op.run()
            finish()
        }
    }

    @objc private func printDone(_ op: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) {
        if success, let url = pdfURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        finish()
    }

    private func finish() {
        webView?.navigationDelegate = nil
        window?.contentView = nil
        window?.close()
        window = nil
        webView = nil
        Self.active.remove(self)
    }
}

// MARK: - Muted conversations (5.3)
//
// Muting moves a conversation to Deleted Items, and every reply that comes in later follows it there,
// without a notification. Moving it back to the Inbox unmutes it. Settings → Blocked & Allowed lists them.

@MainActor @Observable
final class MuteStore {
    static let shared = MuteStore()
    /// Thread ids ("account|threadID") and the conversation's name, so Settings can list them.
    private(set) var muted: [String: String] { didSet { UserDefaults.standard.set(muted, forKey: "mutedConversations") } }
    @ObservationIgnored private var moving: Set<String> = []

    private init() {
        muted = UserDefaults.standard.dictionary(forKey: "mutedConversations") as? [String: String] ?? [:]
    }

    func isMuted(_ c: Conversation) -> Bool { c.threads.contains { muted[$0.id] != nil } }

    /// Asks first (a plain alert, a moment after the click).
    func confirmMute(_ c: Conversation, model: AppModel) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let alert = NSAlert()
            alert.messageText = "Mute “\(c.title)”?"
            alert.informativeText = "It moves to Deleted Items, and so will any replies to it, without telling you. To undo this, move it back to the Inbox."
            alert.addButton(withTitle: "Mute")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { await self.mute(c, model: model) }
        }
    }

    func mute(_ c: Conversation, model: AppModel) async {
        for key in model.memberKeys(c.id) { muted[key] = c.title }
        for t in c.threads { muted[t.id] = c.title }
        if muted.count > 2_000 {
            // Oldest first isn't known, so drop an arbitrary few hundred (old mutes rarely get replies).
            for k in muted.keys.prefix(300) { muted[k] = nil }
        }
        await model.delete(c)
    }

    func unmute(_ c: Conversation) {
        for t in c.threads { muted[t.id] = nil }
    }

    func unmute(key: String) { muted[key] = nil }

    /// Takes muted conversations out of a freshly loaded inbox and sends them to Deleted Items.
    func screen(_ threads: [MailThread], model: AppModel) -> [MailThread] {
        guard !muted.isEmpty else { return threads }
        var keep: [MailThread] = []
        for t in threads {
            guard muted[t.id] != nil else { keep.append(t); continue }
            guard !moving.contains(t.id) else { continue }
            moving.insert(t.id)
            Task {
                try? await model.mail(t.account)?.trash(t.threadID)
                moving.remove(t.id)
            }
        }
        return keep
    }
}

struct MutedSection: View {
    @State private var store = MuteStore.shared

    var body: some View {
        Section("Muted conversations") {
            Text("Muted conversations, and any replies to them, go straight to Deleted Items. Unmute one here, or move it back to the Inbox.")
                .font(.caption).foregroundStyle(.secondary)
            if store.muted.isEmpty {
                Text("Nothing is muted.").foregroundStyle(.secondary)
            } else {
                // One row per conversation name (a merged conversation has several keys).
                let byTitle = Dictionary(grouping: store.muted.keys, by: { store.muted[$0] ?? "" })
                ForEach(byTitle.keys.sorted(), id: \.self) { title in
                    HStack {
                        Image(systemName: "bell.slash.fill").foregroundStyle(.secondary)
                        Text(title.isEmpty ? "(no subject)" : title).lineLimit(1)
                        Spacer()
                        Button("Unmute") { for k in byTitle[title] ?? [] { store.unmute(key: k) } }.controlSize(.small)
                    }
                }
            }
        }
    }
}

/// "Mute Conversation…" (or "Unmute") in a conversation's right-click menu.
struct MuteMenuItem: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    @State private var store = MuteStore.shared

    var body: some View {
        if store.isMuted(conversation) {
            Button("Unmute Conversation") { store.unmute(conversation) }
        } else {
            Button("Mute Conversation…") { store.confirmMute(conversation, model: model) }
        }
    }
}
