import SwiftUI
import AppKit
import WebKit
import CryptoKit

// MARK: - Remote images: permissions and a saved copy (5.4)
//
// Like Thunderbird, you choose how far to trust an email's pictures:
// - Load Images: for this email (remembered, so reopening it doesn't ask again)
// - Always from this sender, or from everyone at their website (for example @mybank.com)
// - Always from everyone (Settings → Privacy), off by default
// Pictures are downloaded once and saved on this Mac. Reopening an email shows the saved copy, so the sender's
// servers aren't contacted again: that's faster, and tracking pixels only fire the first time.

@MainActor @Observable
final class RemoteContent {
    static let shared = RemoteContent()
    private let d = UserDefaults.standard

    enum Reason { case everyone, sender(String), domain(String), message }

    private(set) var messages: [String] { didSet { d.set(messages, forKey: "remoteOKMessages") } }
    private(set) var senders: Set<String> { didSet { d.set(Array(senders), forKey: "remoteOKSenders") } }
    private(set) var domains: Set<String> { didSet { d.set(Array(domains), forKey: "remoteOKDomains") } }
    var everyone: Bool {
        get { access(keyPath: \.everyone); return d.bool(forKey: "alwaysLoadRemote") }
        set { withMutation(keyPath: \.everyone) { d.set(newValue, forKey: "alwaysLoadRemote") } }
    }

    private init() {
        messages = d.stringArray(forKey: "remoteOKMessages") ?? []
        senders = Set(d.stringArray(forKey: "remoteOKSenders") ?? [])
        domains = Set(d.stringArray(forKey: "remoteOKDomains") ?? [])
    }

    /// Why this email's pictures may load (nil = they may not).
    func reason(for m: MailMessage) -> Reason? {
        if everyone { return .everyone }
        let a = MIME.address(m.from).lowercased()
        if senders.contains(a) { return .sender(a) }
        if let dom = SenderRules.domain(of: a) {
            let site = LinkGuard.site(dom)
            if domains.contains(dom) { return .domain(dom) }
            if domains.contains(site) { return .domain(site) }
        }
        if messages.contains(m.id) { return .message }
        return nil
    }

    func allowMessage(_ m: MailMessage) {
        guard !messages.contains(m.id) else { return }
        messages.append(m.id)
        if messages.count > 3_000 { messages.removeFirst(messages.count - 3_000) }
    }

    func allowSender(_ address: String) { senders.insert(address.lowercased()) }
    func allowDomain(_ domain: String) { domains.insert(domain.lowercased()) }

    func revoke(_ r: Reason, for m: MailMessage) {
        switch r {
        case .everyone: everyone = false
        case .sender(let a): senders.remove(a)
        case .domain(let dom): domains.remove(dom)
        case .message: messages.removeAll { $0 == m.id }
        }
        if case .message = r {} else { messages.removeAll { $0 == m.id } }
    }

    func removeSender(_ a: String) { senders.remove(a) }
    func removeDomain(_ dom: String) { domains.remove(dom) }
}

/// Serves an email's pictures from the copy saved on this Mac, downloading each one only the first time.
/// Web views ask it for "pilot-img://" addresses, which `rewrite` puts in place of the real ones.
final class RemoteImageCache: NSObject, WKURLSchemeHandler, @unchecked Sendable {
    static let shared = RemoteImageCache()
    static let scheme = "pilot-img"

    let cache: URLCache = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Images", isDirectory: true)
        return URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 400 * 1024 * 1024, directory: dir)
    }()

    /// No cookies and nothing remembered about you, so pictures can't be used to follow you around.
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.httpCookieStorage = nil
        c.httpShouldSetCookies = false
        c.timeoutIntervalForRequest = 20
        c.httpAdditionalHeaders = ["Accept": "image/*,*/*;q=0.5"]
        return URLSession(configuration: c, delegate: PublicRedirectsOnly(), delegateQueue: nil)      // (8.3)
    }()

    /// Downloads in progress, by the web view's request (only touched on the main thread).
    private var running: [ObjectIdentifier: URLSessionDataTask] = [:]

    var sizeDescription: String {
        ByteCountFormatter.string(fromByteCount: Int64(cache.currentDiskUsage + InlineImageStore.shared.diskUsage), countStyle: .file)
    }

    /// Both kinds: pictures from the web, and (6.0) pictures inside emails.
    func clear() {
        cache.removeAllCachedResponses()
        InlineImageStore.shared.clear()
    }

    // MARK: Swapping addresses

    private static let patterns: [NSRegularExpression] = [
        // <img src="…">, background="…", poster="…"
        try! NSRegularExpression(pattern: "(\\b(?:src|background|poster)\\s*=\\s*)([\"'])(https?://[^\"']+)\\2", options: .caseInsensitive),
        // src=https://… without quotes
        try! NSRegularExpression(pattern: "(\\b(?:src|background)\\s*=\\s*)()(https?://[^\\s>\"']+)", options: .caseInsensitive),
        // CSS url(…)
        try! NSRegularExpression(pattern: "(url\\(\\s*)([\"']?)(https?://[^)\"'\\s]+)\\2", options: .caseInsensitive)
    ]
    private static let srcset = try! NSRegularExpression(pattern: "\\s+srcset\\s*=\\s*([\"'])[^\"']*\\1", options: .caseInsensitive)

    /// The email's HTML with every remote picture pointing at the saved copy instead.
    static func rewrite(_ html: String) -> String {
        var s = html
        // Picture sets (srcset) would bypass this; the plain src is enough.
        s = srcset.stringByReplacingMatches(in: s, range: NSRange(location: 0, length: (s as NSString).length), withTemplate: "")
        for re in patterns {
            let ns = s as NSString
            let matches = re.matches(in: s, range: NSRange(location: 0, length: ns.length))
            guard !matches.isEmpty else { continue }
            let out = NSMutableString(string: s)
            for m in matches.reversed() {
                let raw = ns.substring(with: m.range(at: 3))
                let real = raw.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&#38;", with: "&")
                let q = m.range(at: 2).length > 0 ? ns.substring(with: m.range(at: 2)) : "\""
                let replacement = ns.substring(with: m.range(at: 1)) + q + cacheURL(real) + q
                out.replaceCharacters(in: m.range, with: replacement)
            }
            s = out as String
        }
        return s
    }

    static func cacheURL(_ real: String) -> String {
        let b64 = Data(real.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        return "\(scheme)://i/\(b64)"
    }

    static func original(_ url: URL?) -> URL? {
        guard let url, url.scheme == scheme else { return nil }
        var b64 = String(url.path.dropFirst()).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while b64.count % 4 != 0 { b64 += "=" }
        guard let data = Data(base64Encoded: b64), let s = String(data: data, encoding: .utf8),
              let real = URL(string: s), ["http", "https"].contains(real.scheme?.lowercased() ?? "") else { return nil }
        return real
    }

    // MARK: Answering the web view

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        // (8.3) Only public internet addresses: never a device on your own network.
        guard let real = Self.original(task.request.url), let asked = task.request.url, PublicHost.isAllowed(real) else {
            task.didFailWithError(URLError(.badURL))
            return
        }
        let req = URLRequest(url: real)
        if let hit = cache.cachedResponse(for: req) {
            Self.answer(task, asked: asked, response: hit.response, data: hit.data)
            return
        }
        let key = ObjectIdentifier(task)
        let dt = session.dataTask(with: req) { [weak self] data, resp, err in
            DispatchQueue.main.async {
                guard let self, self.running.removeValue(forKey: key) != nil else { return }   // stopped meanwhile
                if let data, let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                    self.cache.storeCachedResponse(CachedURLResponse(response: http, data: data, storagePolicy: .allowed), for: req)
                    Self.answer(task, asked: asked, response: http, data: data)
                } else {
                    task.didFailWithError(err ?? URLError(.badServerResponse))
                }
            }
        }
        running[key] = dt
        dt.resume()
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        running.removeValue(forKey: ObjectIdentifier(task))?.cancel()
    }

    private static func answer(_ task: any WKURLSchemeTask, asked: URL, response: URLResponse, data: Data) {
        let r = URLResponse(url: asked, mimeType: response.mimeType ?? "application/octet-stream",
                            expectedContentLength: data.count, textEncodingName: nil)
        task.didReceive(r)
        task.didReceive(data)
        task.didFinish()
    }
}

// MARK: - The bar above an email with pictures

struct RemoteImageBar: View {
    let message: MailMessage
    /// Pictures shown just this once (not remembered), from "Load Images".
    @Binding var loadedOnce: Bool
    @State private var rules = RemoteContent.shared

    private var address: String { MIME.address(message.from).lowercased() }
    private var domain: String? {
        guard let dom = SenderRules.domain(of: address) else { return nil }
        let site = LinkGuard.site(dom)
        return SenderRules.sharedDomains.contains(site) ? nil : site
    }

    static func hasRemote(_ html: String) -> Bool {
        html.range(of: "(src|background)\\s*=\\s*[\"']?https?:|url\\(\\s*[\"']?https?:", options: [.regularExpression, .caseInsensitive]) != nil
    }

    var body: some View {
        if Self.hasRemote(message.html) {
            if let r = rules.reason(for: message) {
                // Allowed: say why, quietly, with a way to stop.
                HStack(spacing: 6) {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                    Text(words(for: r)).foregroundStyle(.secondary)
                    Button("Stop") { rules.revoke(r, for: message); loadedOnce = false }
                        .buttonStyle(.link)
                        .pilotTip("Block this email's pictures again")
                    Spacer(minLength: 0)
                }
                .font(.caption)
            } else if !loadedOnce {
                HStack(spacing: 8) {
                    Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
                    Text("Pictures from the internet are blocked to protect your privacy.").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Load Images") { rules.allowMessage(message); loadedOnce = true }
                        .controlSize(.small)
                        .pilotTip("Show this email's pictures. They're saved on your Mac, so they don't download again next time")
                    Menu("Always Load From") {
                        Button("This Sender (\(address))") { rules.allowSender(address) }
                        if let domain { Button("Everyone at \(domain)") { rules.allowDomain(domain) } }
                        Divider()
                        Button("Every Sender…") { askEveryone() }
                    }
                    .menuStyle(.button)
                    .controlSize(.small)
                    .fixedSize()
                    .pilotTip("Always show pictures from this sender, or their whole website")
                }
            }
        }
    }

    private func words(for r: RemoteContent.Reason) -> String {
        switch r {
        case .everyone: return "Pictures load for every sender (Settings → Privacy)."
        case .sender(let a): return "Pictures load because you allow \(a)."
        case .domain(let dom): return "Pictures load because you allow everyone at \(dom)."
        case .message: return "Pictures load for this email (saved on your Mac)."
        }
    }

    private func askEveryone() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let alert = NSAlert()
            alert.messageText = "Load pictures in every email?"
            alert.informativeText = "Many marketing emails use invisible pictures to see when and where you open them. With this on, they can. You can change it in Settings → Privacy."
            alert.addButton(withTitle: "Load for Everyone")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { rules.everyone = true }
        }
    }
}

// MARK: - Settings → Privacy

struct RemoteContentSettings: View {
    @State private var rules = RemoteContent.shared
    @State private var size = RemoteImageCache.shared.sizeDescription
    @AppStorage("plainTextView") private var plainView = false

    var body: some View {
        @Bindable var rules = rules
        Section("Pictures in emails") {
            Toggle("Always load pictures for every sender", isOn: $rules.everyone)
            Text("Off is safer: many marketing emails use invisible pictures to track when and where you open them. When it's off, each email shows Load Images, and Always Load From for senders you trust.")
                .font(.caption).foregroundStyle(.secondary)
            if !rules.senders.isEmpty || !rules.domains.isEmpty {
                ForEach(rules.domains.sorted(), id: \.self) { dom in
                    HStack {
                        Image(systemName: "globe").foregroundStyle(.secondary)
                        Text("Everyone at \(dom)")
                        Spacer()
                        Button("Remove") { rules.removeDomain(dom) }.controlSize(.small)
                    }
                }
                ForEach(rules.senders.sorted(), id: \.self) { a in
                    HStack {
                        Image(systemName: "person").foregroundStyle(.secondary)
                        Text(a)
                        Spacer()
                        Button("Remove") { rules.removeSender(a) }.controlSize(.small)
                    }
                }
            }
            LabeledContent("Pictures saved on this Mac", value: size)
            Button("Clear Saved Pictures") { RemoteImageCache.shared.clear(); size = RemoteImageCache.shared.sizeDescription }
            Text("Pictures from the web are downloaded once and kept here (up to about 400 MB), so emails open faster and senders don't see you open them again. Pictures that come inside emails are kept too (up to about 200 MB), so those emails open with them straight away, even offline. The oldest go first.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Section("Reading") {
            Toggle("Show emails as plain text", isOn: $plainView)
            Text("Just the words: no pictures, colours or layout. Each email also has a Plain Text / Original button to switch.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - Plain text view

enum PlainView {
    private static let link = try! NSRegularExpression(pattern: "https?://[^\\s<>\"]+", options: .caseInsensitive)

    /// The email as plain text, safe to show: the words, with web addresses still clickable.
    static func html(_ emailHTML: String) -> String {
        let text = MIME.plainText(emailHTML)
        let escaped = text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let ns = escaped as NSString
        let out = NSMutableString(string: escaped)
        for m in link.matches(in: escaped, range: NSRange(location: 0, length: ns.length)).reversed() {
            let u = ns.substring(with: m.range)
            out.replaceCharacters(in: m.range, with: "<a href=\"\(u.replacingOccurrences(of: "\"", with: "%22"))\">\(u)</a>")
        }
        return "<div class=\"pilot-plain\">\(out)</div>"
    }
}

// MARK: - Pictures inside emails, saved on this Mac (6.0)
//
// Some emails carry their pictures with them (a logo in a signature, a photo pasted into the text) instead of
// linking to the web. Before 6.0 those were downloaded again each time Pilot Mail started. Now the first download
// is kept in Application Support/PilotMail/Inline: one file per email, up to about 200 MB, the least recently
// opened removed first. Settings → Privacy → Clear Saved Pictures empties it.

final class InlineImageStore: @unchecked Sendable {
    static let shared = InlineImageStore()

    private let queue = DispatchQueue(label: "PilotMail.inline", qos: .utility)
    private let dir: URL
    private let limit = 200 * 1024 * 1024
    private var writes = 0                      // only touched on `queue`

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        dir = base.appendingPathComponent("PilotMail/Inline", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func file(_ key: String) -> URL {
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(hash + ".plist")
    }

    /// The saved pictures for an email ("account|message ID"), keyed by Content-ID.
    func load(_ key: String) async -> [String: Data]? {
        let url = file(key)
        return await withCheckedContinuation { (c: CheckedContinuation<[String: Data]?, Never>) in
            queue.async {
                let found = (try? Data(contentsOf: url)).flatMap { try? PropertyListDecoder().decode([String: Data].self, from: $0) }
                // Opened again: it moves to the back of the queue for removal.
                if found != nil { try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path) }
                c.resume(returning: found)
            }
        }
    }

    func save(_ images: [String: Data], for key: String) {
        let url = file(key)
        queue.async {
            guard let data = try? PropertyListEncoder().encode(images) else { return }
            try? data.write(to: url, options: .atomic)
            self.writes += 1
            if self.writes % 20 == 1 { self.prune() }
        }
    }

    /// Down to the limit, least recently opened first.
    private func prune() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys)) ?? []
        var items = files.compactMap { u -> (URL, Int, Date)? in
            guard let v = try? u.resourceValues(forKeys: Set(keys)) else { return nil }
            return (u, v.fileSize ?? 0, v.contentModificationDate ?? .distantPast)
        }
        var total = items.reduce(0) { $0 + $1.1 }
        guard total > limit else { return }
        items.sort { $0.2 < $1.2 }
        for (u, size, _) in items where total > limit * 9 / 10 {
            try? FileManager.default.removeItem(at: u)
            total -= size
        }
    }

    var diskUsage: Int {
        queue.sync {
            let files = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        }
    }

    func clear() {
        queue.sync {
            for u in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
                try? FileManager.default.removeItem(at: u)
            }
        }
    }
}

// MARK: - Only pictures from the internet (8.3)
//
// An email could point a "picture" at a device on your own network (a router's settings page, a printer…) to
// poke at it, or to learn things about your home network. Pictures are only fetched from public addresses,
// and a redirect to a private one is refused too.

enum PublicHost {
    static func isAllowed(_ url: URL?) -> Bool {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
              var host = url.host?.lowercased(), !host.isEmpty else { return false }
        if host.hasPrefix("[") { host = String(host.dropFirst().dropLast()) }
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local")
            || host.hasSuffix(".internal") || host.hasSuffix(".lan") || host.hasSuffix(".home.arpa") || !host.contains(".") && !host.contains(":") {
            return false
        }
        // Numbers instead of a name: refuse the private ranges.
        let parts = host.split(separator: ".").compactMap { Int($0) }
        if parts.count == 4 && host.split(separator: ".").count == 4 {
            let (a, b) = (parts[0], parts[1])
            if a == 0 || a == 10 || a == 127 || a >= 224 { return false }
            if a == 169 && b == 254 { return false }
            if a == 172 && (16...31).contains(b) { return false }
            if a == 192 && b == 168 { return false }
            if a == 100 && (64...127).contains(b) { return false }      // carrier-grade NAT
        }
        if host.contains(":") {        // IPv6
            if host == "::1" || host == "::" || host.hasPrefix("fe80") || host.hasPrefix("fc") || host.hasPrefix("fd")
                || host.hasPrefix("::ffff:") { return false }
        }
        return true
    }
}

/// Follows a redirect only if it still goes to the public internet.
final class PublicRedirectsOnly: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(PublicHost.isAllowed(request.url) ? request : nil)
    }
}
