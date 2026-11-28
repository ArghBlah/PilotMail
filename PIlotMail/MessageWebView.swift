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
    var highlight: [String] = []      // search words to mark in yellow
    var sender: String = ""           // who sent it (for scam-link warnings)
    var plain = false                 // (5.4) show just the words
    @Binding var height: CGFloat
    let registry: WebViewRegistry

    func makeCoordinator() -> Coordinator { Coordinator(height: $height) }

    /// One private (never saved) store shared by every email, instead of a new one per message:
    /// a long conversation used to start a separate one for each email it showed.
    @MainActor static let sharedStore = WKWebsiteDataStore.nonPersistent()

    func makeNSView(context: Context) -> PassThroughWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = Self.sharedStore
        // (5.4) Remote pictures come from the copy saved on this Mac.
        config.setURLSchemeHandler(RemoteImageCache.shared, forURLScheme: RemoteImageCache.scheme)
        let wv = PassThroughWebView(frame: .zero, configuration: config)
        wv.navigationDelegate = context.coordinator
        wv.allowsBackForwardNavigationGestures = false
        let coordinator = context.coordinator
        wv.onLayout = { [weak coordinator] width in coordinator?.measureSoon(width: width) }
        coordinator.webView = wv
        registry.register(messageID, wv)
        load(wv, coordinator)
        return wv
    }

    func updateNSView(_ wv: PassThroughWebView, context: Context) {
        context.coordinator.height = $height
        if context.coordinator.loadedSignature != signature { load(wv, context.coordinator) }
    }

    /// Tell SwiftUI the size directly, so it never asks the web view itself (whose answer depends
    /// on the email it's showing, and so on the height SwiftUI just gave it: a layout loop).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: PassThroughWebView, context: Context) -> CGSize? {
        let w = proposal.width ?? 480
        return CGSize(width: w.isFinite ? w : 480, height: height)
    }

    /// When the email scrolls away or the conversation closes: stop it and let go of everything it held.
    static func dismantleNSView(_ wv: PassThroughWebView, coordinator: Coordinator) {
        coordinator.alive = false          // answers still on their way are ignored
        coordinator.finishShowing()
        wv.stopLoading()
        wv.navigationDelegate = nil
        wv.onLayout = nil
        coordinator.webView = nil
    }

    private var signature: String { "\(messageID)|\(allowRemote)|\(plain)|\(inline.count)|\(highlight.joined(separator: "\u{1F}"))" }

    private func load(_ wv: WKWebView, _ c: Coordinator) {
        c.loadedSignature = signature
        c.highlight = highlight
        c.linkSource = html
        c.sender = sender
        c.finishShowing()
        c.showing = PilotPerf.begin("Show email")
        // Hand WebKit the exact bytes and say they're UTF-8, so nothing inside the email can change that.
        wv.load(Data(document.utf8), mimeType: "text/html", characterEncodingName: "utf-8",
                baseURL: URL(string: "about:blank")!)
    }

    /// (8.3) What kind of picture the bytes are, for a data: address.
    private static func imageType(_ data: Data) -> String {
        let b = [UInt8](data.prefix(16))
        if b.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "image/png" }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) { return "image/jpeg" }
        if b.starts(with: [0x47, 0x49, 0x46]) { return "image/gif" }
        if b.count >= 12, Array(b[0...3]) == [0x52, 0x49, 0x46, 0x46], Array(b[8...11]) == [0x57, 0x45, 0x42, 0x50] { return "image/webp" }
        if let head = String(data: data.prefix(256), encoding: .utf8), head.contains("<svg") { return "image/svg+xml" }
        return "image/png"
    }

    private var document: String {
        var body = plain ? PlainView.html(html) : html
        // Belt and braces: strip scripts even though JavaScript is off.
        body = body.replacingOccurrences(of: "<script[\\s\\S]*?</script>", with: "", options: [.regularExpression, .caseInsensitive])
        // The email's own charset declaration no longer applies: we've already decoded it.
        // (8.3) No <meta> at all (a refresh could try to load another page) and no <base> (it changes where links go).
        body = body.replacingOccurrences(of: "<meta[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        body = body.replacingOccurrences(of: "<base[^>]*>", with: "", options: [.regularExpression, .caseInsensitive])
        for (cid, data) in inline {
            // (8.3) The picture's real type (not always PNG), and cid: written in any capitals.
            body = body.replacingOccurrences(of: "cid:\(cid)", with: "data:\(Self.imageType(data));base64,\(data.base64EncodedString())",
                                             options: .caseInsensitive)
        }
        if allowRemote && !plain { body = RemoteImageCache.rewrite(body) }
        let pictures = allowRemote && !plain ? " \(RemoteImageCache.scheme):" : ""
        // (8.3) Style sheets and fonts only from inside the email, or through the picture copy on this Mac,
        // so nothing loads straight from the sender's server (that's how emails tell when you've opened them).
        let csp = "default-src 'none'; img-src data:\(pictures); style-src 'unsafe-inline'; font-src data:\(pictures); form-action 'none'; frame-src 'none'; media-src 'none'; object-src 'none'"
        return """
        <!doctype html><html><head><meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="\(csp)">
        <style>
        html,body{margin:0;padding:0;background:#fff;color:#1b1b1b;font:14px/1.45 -apple-system,Helvetica,sans-serif;}
        #pilot-root{padding:6px 20px 10px;overflow-wrap:anywhere;}   /* (7.7) 20: the same inset as the sender line above */
        img{max-width:100%;height:auto;}
        blockquote{border-left:3px solid #d0d0d0;margin:6px 0 6px 4px;padding-left:10px;color:#555;}
        pre{white-space:pre-wrap;}
        .pilot-plain{white-space:pre-wrap;font:14px/1.55 -apple-system,Helvetica,sans-serif;}
        mark.pilot-hit{background:#ffe066;color:inherit;border-radius:2px;padding:0 1px;box-shadow:0 0 0 1px #f5c400;}
        </style></head><body><div id="pilot-root">\(body)</div></body></html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var height: Binding<CGFloat>
        weak var webView: WKWebView?
        var loadedSignature = ""
        var highlight: [String] = []
        var linkSource = ""            // (5.2) the email's HTML and sender, for checking clicked links
        var sender = ""
        var alive = true
        private var pending = false
        /// The last few heights reported, to spot a bounce between two sizes.
        private var recent: [CGFloat] = []
        /// Set when the height bounced: resizing stops re-measuring until the width really changes.
        private var settledWidth: CGFloat?

        init(height: Binding<CGFloat>) { self.height = height }

        /// The "Show email" bar in Instruments, from load to finished.
        var showing: PilotPerf.Span?
        func finishShowing() {
            if let s = showing { PilotPerf.end(s); showing = nil }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            finishShowing()
            recent = []
            settledWidth = nil
            markSearchWords()
            measure()
        }

        /// Wraps each search word in a yellow <mark>. Runs in the app's own script world; the email's scripts stay off.
        func markSearchWords() {
            let terms = highlight.filter { !$0.isEmpty }
            guard !terms.isEmpty, let data = try? JSONSerialization.data(withJSONObject: terms),
                  let json = String(data: data, encoding: .utf8) else { return }
            let js = """
            (function(terms){
              var root=document.getElementById("pilot-root"); if(!root) return 0;
              var esc=function(s){return s.replace(/[.*+?^${}()|[\\]\\\\]/g,"\\\\$&");};
              var re=new RegExp("("+terms.map(esc).join("|")+")","gi");
              var walker=document.createTreeWalker(root,NodeFilter.SHOW_TEXT,null);
              var nodes=[],n; while((n=walker.nextNode())){ if(n.parentNode && !/^(STYLE|SCRIPT|MARK)$/.test(n.parentNode.nodeName)) nodes.push(n); }
              var count=0;
              nodes.forEach(function(node){
                var t=node.nodeValue; re.lastIndex=0; if(!re.test(t)) return;
                var frag=document.createDocumentFragment(), last=0; re.lastIndex=0; var m;
                while((m=re.exec(t))){
                  if(m.index>last) frag.appendChild(document.createTextNode(t.slice(last,m.index)));
                  var mk=document.createElement("mark"); mk.className="pilot-hit"; mk.textContent=m[0]; frag.appendChild(mk);
                  last=m.index+m[0].length; count++;
                  if(m[0].length===0){re.lastIndex++;}
                }
                if(last<t.length) frag.appendChild(document.createTextNode(t.slice(last)));
                node.parentNode.replaceChild(frag,node);
              });
              return count;
            })(\(json))
            """
            webView?.evaluateJavaScript(js, in: nil, in: .defaultClient) { _ in }
        }

        func measureSoon(width: CGFloat) {
            if let settled = settledWidth {
                guard abs(width - settled) > 40 else { return }
                settledWidth = nil
                recent = []
            }
            guard alive, !pending else { return }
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
            guard alive else { return }
            webView?.evaluateJavaScript(js, in: nil, in: .defaultClient) { [weak self] result in
                if case .success(let v) = result, let h = (v as? NSNumber)?.doubleValue, h > 0 {
                    self?.report(CGFloat(min(h, 20000)).rounded())
                }
            }
        }

        /// Passes a new height to SwiftUI, safely:
        /// - never in the middle of SwiftUI's own update (it waits for the next turn of the run loop),
        /// - never animated (an animated height re-lays out the email on every frame),
        /// - and if it starts bouncing between two heights (a scroll bar appearing and disappearing
        ///   changes the width, which changes the height, which brings the scroll bar back…), it settles
        ///   on the taller one and stops. That bounce is what froze the app after "Load images".
        private func report(_ new: CGFloat) {
            guard alive, abs(height.wrappedValue - new) > 2 else { return }
            recent.append(new)
            if recent.count > 4 { recent.removeFirst() }
            var value = new
            if recent.count == 4, abs(recent[0] - recent[2]) <= 2, abs(recent[1] - recent[3]) <= 2 {
                value = max(recent[2], recent[3])
                settledWidth = webView?.bounds.width ?? 0
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.alive, abs(self.height.wrappedValue - value) > 2 else { return }
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { self.height.wrappedValue = value }
            }
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            if action.navigationType == .linkActivated, let url = action.request.url {
                // (5.2) Checked for scams first; asks before opening a dangerous one.
                LinkGuard.shared.open(url, html: linkSource, sender: sender)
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
    var onLayout: ((CGFloat) -> Void)?
    private var lastWidth: CGFloat = 0
    override func scrollWheel(with event: NSEvent) { nextResponder?.scrollWheel(with: event) }
    override func layout() {
        super.layout()
        if abs(bounds.width - lastWidth) > 1 { lastWidth = bounds.width; onLayout?(bounds.width) }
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
