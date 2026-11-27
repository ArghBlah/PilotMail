import SwiftUI
import AppKit
import WebKit

// MARK: - The earlier email, under what you're writing (8.2)
//
// Replies and forwards show the email you're answering underneath your message, formatted the way it
// arrived, like other mail apps. It's sent the same way: your words, your signature, then the earlier email
// in a quote (a forward keeps its "Forwarded message" lines). Untick Include to leave it out, or click
// Edit as Text to change its words (that sends it as plain text, without its formatting and pictures).

enum QuotedEmail {

    /// Text as HTML: special characters made safe, line breaks kept. (Its own copy, so building a reply
    /// doesn't need the main thread.)
    static func text(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "\n", with: "<br>")
    }
    /// "On 27 Nov 2026, Anna wrote:" and the email in a quote bar, as HTML.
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
    /// (those could restyle your own words), and plain-text emails get their line breaks.
    static func inner(_ html: String) -> String {
        guard html.contains("<") else { return text(html) }
        var s = html
        // The <body>'s contents, if it's a whole page.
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

/// The panel under the writing area.
struct QuotedEmailPanel: View {
    @Binding var draft: ComposeDraft
    @State private var confirmEdit = false

    private var included: Bool { draft.leaveOutQuote != true }
    private var isForward: Bool { draft.quote.hasPrefix("----------") }
    private var formatted: Bool { draft.quoteHTML != nil && !draft.isPlain }

    private var title: String {
        if isForward { return "Forwarded message" }
        return draft.quote.split(separator: "\n").first.map(String.init) ?? "Earlier email"
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: isForward ? "arrowshape.turn.up.right" : "text.quote")
                    .foregroundStyle(.secondary)
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                if formatted {
                    Button("Edit as Text") { confirmEdit = true }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(!included)
                        .help("Change the earlier email's words before sending")
                }
                Toggle("Include", isOn: Binding(get: { included }, set: { draft.leaveOutQuote = $0 ? nil : true }))
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .help(isForward ? "Untick to send just your message, without the email you're forwarding"
                                    : "Untick to send just your reply, without the earlier email underneath")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            Divider()

            Group {
                if let html = draft.quoteHTML, formatted {
                    QuotedEmailWebView(html: html)
                } else {
                    TextEditor(text: $draft.quote)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                }
            }
            .opacity(included ? 1 : 0.35)
            .overlay {
                if !included {
                    Text(isForward ? "Not included: only your message is sent." : "Not included: only your reply is sent.")
                        .font(.callout)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.regularMaterial, in: Capsule())
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
        .confirmationDialog("Edit the earlier email as text?", isPresented: $confirmEdit) {
            Button("Edit as Text") { draft.quoteHTML = nil }
        } message: {
            Text("You can change its words, but it's then sent as plain text, without its formatting and pictures.")
        }
    }
}

/// The earlier email, formatted, read-only. No scripts, nothing loaded from the internet (so senders can't see
/// you opened it again), and links open in your browser.
struct QuotedEmailWebView: NSViewRepresentable {
    let html: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        let wv = WKWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        return wv
    }

    func updateNSView(_ wv: WKWebView, context: Context) {
        guard context.coordinator.loaded != html else { return }
        context.coordinator.loaded = html
        let page = """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src data:">
        <style>
        :root { color-scheme: light; }
        html { background: #fff; }
        body { font: 13px -apple-system, Helvetica, Arial, sans-serif; line-height: 1.4; color: #333; margin: 10px 14px; word-wrap: break-word; }
        img { max-width: 100%; height: auto; }
        table { max-width: 100% !important; }
        </style></head><body>\(html)</body></html>
        """
        wv.loadHTMLString(page, baseURL: nil)
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded: String?

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated, let url = action.request.url {
                await MainActor.run { _ = NSWorkspace.shared.open(url) }
                return .cancel
            }
            return .allow
        }
    }
}
