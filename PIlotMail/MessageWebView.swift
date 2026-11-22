import SwiftUI
import WebKit

/// Shows one email's HTML safely:
/// - The email's own JavaScript never runs.
/// - Remote images/fonts/styles are blocked until you allow them (stops tracking pixels).
/// - Nothing is stored (no cookies), forms can't submit, and clicked links open in your browser.
struct MessageWebView: NSViewRepresentable {
    let messageID: String
    let html: String
    let allowRemote: Bool
    let inline: [String: Data]
    @Binding var height: CGFloat
    let registry: WebViewRegistry

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    func makeNSView(context: Context) -> PassThroughWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()
        let wv = PassThroughWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = false
        let coordinator = context.coordinator
        wv.onLayout = { [weak coordinator] in coordinator?.measureSoon() }
        coordinator.webView = wv
        registry.register(messageID, wv)
        load(wv, coordinator)
        return wv
    }

    func updateNSView(_ wv: PassThroughWebView, context: Context) {
        context.coordinator.height = $height
        if context.coordinator.loadedSignature != signature { load(wv, context.coordinator) }
    }

    private var signature: String { "\(messageID)|\(allowRemote)|\(inline.count)" }

    private func load(_ wv: WKWebView, _ c: Coordinator) {
        c.loadedSignature = signature
        // Hand WebKit the exact bytes and say they're UTF-8, so nothing inside the email can change that.
        wv.load(Data(document.utf8), mimeType: "text/html", characterEncodingName: "utf-8",
                baseURL: URL(string: "about:blank")!)
    }

    private var document: String {
        var body = html
        // Belt and braces: strip scripts even though JavaScript is off.
        body = body.replacingOccurrences(of: "<script[\\s\\S]*?</script>", with: "", options: [.regularExpression, .caseInsensitive])
        // The email's own charset declaration no longer applies: we've already decoded it.
        body = body.replacingOccurrences(of: "<meta[^>]*charset[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        for (cid, data) in inline {
            body = body.replacingOccurrences(of: "cid:\(cid)", with: "data:image/png;base64,\(data.base64EncodedString())")
        }
        let remote = allowRemote ? " https: http:" : ""
        let csp = "default-src 'none'; img-src data:\(remote); style-src 'unsafe-inline'\(remote); font-src data:\(remote); form-action 'none'; frame-src 'none'; media-src 'none'; object-src 'none'"
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <style>
        html,body{margin:0;padding:0;background:#fff;color:#1b1b1b;font:14px/1.45 -apple-system,Helvetica,sans-serif;}
        #pilot-root{padding:4px 2px 8px;overflow-wrap:anywhere;}
        img{max-width:100%;height:auto;}
        blockquote{border-left:3px solid #d0d0d0;margin:6px 0 6px 4px;padding-left:10px;color:#555;}
        pre{white-space:pre-wrap;}
        </style></head><body><div id="pilot-root">\(body)</div></body></html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var height: Binding<CGFloat>
        weak var webView: WKWebView?
        var loadedSignature = ""
        private var pending = false

        init(height: Binding<CGFloat>) { self.height = height }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { measure() }

        func measureSoon() {
            guard !pending else { return }
            pending = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.pending = false
                self?.measure()
            }
        }

        /// Shrinks too-wide emails to fit, then reports the content height so the view can size itself.
        func measure() {
            let js = """
            (function(){
              var r=document.getElementById('pilot-root'); if(!r) return 0;
              r.style.zoom=1;
              var w=document.documentElement.clientWidth, s=r.scrollWidth, z=1;
              if(s>w+4){ z=w/s; r.style.zoom=z; }
              return Math.ceil(r.scrollHeight*z)+12;
            })()
            """
            webView?.evaluateJavaScript(js, in: nil, in: .defaultClient) { [weak self] result in
                if case .success(let v) = result, let h = (v as? NSNumber)?.doubleValue, h > 0 {
                    let new = CGFloat(min(h, 20000))
                    if abs((self?.height.wrappedValue ?? 0) - new) > 2 { self?.height.wrappedValue = new }
                }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated, let url = action.request.url {
                if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
                return .cancel
            }
            // Only the initial load of the email itself is allowed.
            let scheme = action.request.url?.scheme ?? "about"
            return scheme == "about" && action.targetFrame?.isMainFrame == true ? .allow : .cancel
        }
    }
}

/// A web view that lets the surrounding list scroll (instead of scrolling itself) and reports size changes.
final class PassThroughWebView: WKWebView {
    var onLayout: (() -> Void)?
    private var lastWidth: CGFloat = 0
    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
    override func layout() {
        super.layout()
        if abs(bounds.width - lastWidth) > 1 { lastWidth = bounds.width; onLayout?() }
    }
}

/// Keeps track of each message's web view so we can read what text you've highlighted.
@MainActor
final class WebViewRegistry {
    private var views: [String: WeakBox] = [:]
    private final class WeakBox { weak var view: WKWebView?; init(_ v: WKWebView) { view = v } }

    func register(_ id: String, _ v: WKWebView) { views[id] = WeakBox(v) }

    /// The highlighted text in a message, or "" if nothing is highlighted.
    func selectedText(in messageID: String) async -> String {
        guard let wv = views[messageID]?.view else { return "" }
        return await withCheckedContinuation { cont in
            wv.evaluateJavaScript("window.getSelection().toString()", in: nil, in: .defaultClient) { result in
                if case .success(let v) = result, let s = v as? String { cont.resume(returning: s) }
                else { cont.resume(returning: "") }
            }
        }
    }
}
