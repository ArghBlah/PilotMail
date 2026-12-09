import Foundation
import CryptoKit

// MARK: - Link Guard Core (Cross-platform, no AppKit/UIKit dependencies)
//
// Full-strength scam-link engine shared by macOS (LinkGuard) and iOS (PhoneLinkGuard):
// 1. Local checks: hidden @ authority, bare IP, shown-domain vs real-site mismatch (exempting click counters,
//    sender's own site, same-brand sites), 30+ brand impersonation rules, xn-- punycode, shorteners, downloads.
// 2. Google Safe Browsing v5 (hash prefixes, privacy-preserving, server cacheDuration).
// 3. Spamhaus Domain Blocklist (DQS DNS lookups via allAtOnce, 1-hour cache, 10k entry cap).

/// Represents a link found in an email.
public struct EmailLink: Hashable, Sendable {
    public let url: URL
    public let text: String
    public init(url: URL, text: String) { self.url = url; self.text = text }
}

/// Risk level for a link.
public enum LinkRisk: Int, Comparable, Sendable {
    case none, caution, danger
    public static func < (a: LinkRisk, b: LinkRisk) -> Bool { a.rawValue < b.rawValue }
}

/// A finding from link checking.
public struct LinkFinding: Identifiable, Hashable, Sendable {
    public var id: String { url.absoluteString + "|" + reason }
    public let url: URL
    public let risk: LinkRisk
    public let reason: String
    public var host: String { url.host?.lowercased() ?? url.absoluteString }
    public init(url: URL, risk: LinkRisk, reason: String) { self.url = url; self.risk = risk; self.reason = reason }
}

/// Shared stateless link parsing, local heuristics, and Safe Browsing / Spamhaus helpers.
public enum LinkGuardCore {

    public static let sbKeychainItem = "PilotMail.safeBrowsingKey"
    public static let shKeychainItem = "PilotMail.spamhausKey"
    public static let maxShCacheEntries = 10_000

    // MARK: Finding links in HTML

    private static let anchor: NSRegularExpression = {
        do {
            return try NSRegularExpression(
                pattern: "<a\\b[^>]*?\\bhref\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))[^>]*>(.*?)</a\\s*>",
                options: [.caseInsensitive, .dotMatchesLineSeparators]
            )
        } catch {
            fatalError("Invalid anchor regex: \(error)")
        }
    }()

    private static let tag: NSRegularExpression = {
        do { return try NSRegularExpression(pattern: "<[^>]+>") }
        catch { fatalError("Invalid tag regex: \(error)") }
    }()

    /// The web links in an email, with the words shown for each (first 300).
    public static func links(in html: String) -> [EmailLink] {
        let ns = html as NSString
        var out: [EmailLink] = []
        var seen = Set<String>()
        for m in anchor.matches(in: html, range: NSRange(location: 0, length: ns.length)).prefix(300) {
            var href = ""
            for g in 1...3 where m.range(at: g).location != NSNotFound {
                href = ns.substring(with: m.range(at: g))
                break
            }
            href = entities(href).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: href) ?? URL(string: href.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? ""),
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { continue }
            let inner = m.range(at: 4).location != NSNotFound ? ns.substring(with: m.range(at: 4)) : ""
            let plain = tag.stringByReplacingMatches(in: inner, range: NSRange(location: 0, length: (inner as NSString).length), withTemplate: " ")
            let text = entities(plain).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let key = url.absoluteString + "|" + text
            if seen.insert(key).inserted { out.append(EmailLink(url: url, text: text)) }
        }
        return out
    }

    private static func entities(_ s: String) -> String {
        guard s.contains("&") else { return s }
        return s.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#x2F;", with: "/")
    }

    /// One warning per link, worst first.
    public static func tidy(_ list: [LinkFinding]) -> [LinkFinding] {
        var best: [URL: LinkFinding] = [:]
        for f in list where f.risk > .none {
            if let b = best[f.url], b.risk >= f.risk { continue }
            best[f.url] = f
        }
        return best.values.sorted { $0.risk != $1.risk ? $0.risk > $1.risk : $0.host < $1.host }
    }

    // MARK: Website names

    private static let twoPartEndings: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "com.au", "net.au", "org.au", "co.nz", "co.jp", "co.kr",
        "com.br", "com.mx", "co.in", "co.za", "com.cn", "com.tw", "com.sg", "com.hk", "com.tr", "co.il", "com.ar"
    ]

    public static func site(_ host: String) -> String {
        let parts = host.lowercased().split(separator: ".").map(String.init)
        guard parts.count > 2 else { return parts.joined(separator: ".") }
        let lastTwo = parts.suffix(2).joined(separator: ".")
        return twoPartEndings.contains(lastTwo) ? parts.suffix(3).joined(separator: ".") : lastTwo
    }

    public static func domain(of address: String) -> String? {
        guard let at = address.lastIndex(of: "@") else { return nil }
        let d = String(address[address.index(after: at)...]).lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        return d.isEmpty ? nil : d
    }

    public static func isIP(_ host: String) -> Bool {
        host.contains(":") || host.range(of: "^[0-9]+(\\.[0-9]+){3}$", options: .regularExpression) != nil
            || host.range(of: "^[0-9]+$", options: .regularExpression) != nil
    }

    // MARK: Local heuristics

    private static let clickCounters: Set<String> = [
        "list-manage.com", "mailchi.mp", "mcusercontent.com", "sendgrid.net", "mandrillapp.com", "hubspotlinks.com",
        "hubspot.com", "hs-sites.com", "exacttarget.com", "exct.net", "sailthru.com", "rs6.net", "constantcontact.com",
        "klaviyomail.com", "kmail-lists.com", "klclick.com", "klclick1.com", "awstrack.me", "mailgun.org", "mailgun.net",
        "mlsend.com", "sparkpostmail.com", "createsend.com", "createsend1.com", "cmail19.com", "cmail20.com",
        "substack.com", "convertkit-mail.com", "convertkit-mail2.com", "ck.page", "beehiiv.com", "mlink.beehiiv.com",
        "google.com", "safelinks.protection.outlook.com", "outlook.com", "urldefense.com", "urldefense.proofpoint.com",
        "mimecast.com", "linkedin.com", "lnkd.in", "facebook.com", "t.co", "pstmrk.it", "postmarkapp.com",
        "emltrk.com", "e2ma.net", "icptrack.com", "ccsend.com", "salesforce.com", "marketo.com", "mktoweb.com",
        "eloqua.com", "en25.com", "braze.com", "iterable.com", "links.iterable.com", "customer.io", "mjt.lu",
        "sendibt3.com", "sendinblue.com", "brevo.com", "aweber.com", "getresponse.com", "zohocampaigns.com",
        "medium.com", "nextdoor.com", "evernote.com", "youtube.com", "mailerlite.com", "flodesk.com"
    ]

    private static let shorteners: Set<String> = [
        "bit.ly", "tinyurl.com", "t.ly", "is.gd", "cutt.ly", "rebrand.ly", "ow.ly", "buff.ly", "shorturl.at",
        "rb.gy", "tiny.cc", "s.id", "v.gd", "goo.su", "short.io", "bl.ink", "tr.ee", "qrco.de", "shorturl.gg"
    ]

    private static let brands: [String: Set<String>] = [
        "paypal": ["paypal.com", "paypal.me", "paypalobjects.com"],
        "apple": ["apple.com", "icloud.com", "me.com", "apple.news", "mzstatic.com"],
        "icloud": ["icloud.com", "apple.com"],
        "appleid": ["apple.com"],
        "amazon": ["amazon.com", "amazon.co.uk", "amazon.ca", "amazon.de", "amazon.fr", "amazon.es", "amazon.it",
                   "amazon.com.au", "amazon.co.jp", "amazon.in", "amazon.com.mx", "amazon-adsystem.com", "amazontrust.com"],
        "microsoft": ["microsoft.com", "live.com", "office.com", "office365.com", "microsoftonline.com", "outlook.com", "microsoft365.com", "msn.com"],
        "office365": ["office.com", "office365.com", "microsoft.com"],
        "outlook": ["outlook.com", "live.com", "office.com", "office365.com", "microsoft.com"],
        "netflix": ["netflix.com", "nflxext.com"],
        "google": ["google.com", "gmail.com", "youtube.com", "google-analytics.com", "googletagmanager.com",
                   "googleapis.com", "gstatic.com", "googlesyndication.com", "googleadservices.com"],
        "gmail": ["gmail.com", "google.com"],
        "chase": ["chase.com", "jpmorganchase.com", "jpmorgan.com"],
        "wellsfargo": ["wellsfargo.com", "wf.com"],
        "bankofamerica": ["bankofamerica.com", "bofa.com"],
        "citibank": ["citibank.com", "citi.com"],
        "usps": ["usps.com"],
        "ups": ["ups.com"],
        "fedex": ["fedex.com"],
        "dhl": ["dhl.com", "dhl.de"],
        "irs": ["irs.gov"],
        "venmo": ["venmo.com"],
        "zelle": ["zellepay.com"],
        "coinbase": ["coinbase.com"],
        "facebook": ["facebook.com", "fb.com", "meta.com", "facebookmail.com"],
        "instagram": ["instagram.com"],
        "dropbox": ["dropbox.com", "dropboxusercontent.com", "dropboxmail.com"],
        "docusign": ["docusign.com", "docusign.net"],
        "walmart": ["walmart.com"],
        "costco": ["costco.com"],
        "comcast": ["comcast.com", "comcast.net", "xfinity.com"],
        "xfinity": ["xfinity.com", "comcast.com", "comcast.net"],
        "verizon": ["verizon.com", "verizonwireless.com"],
        "tmobile": ["t-mobile.com"],
        "geeksquad": ["geeksquad.com", "bestbuy.com"],
        "norton": ["norton.com", "nortonlifelock.com", "gen.digital"],
        "mcafee": ["mcafee.com"],
        "ebay": ["ebay.com", "ebay.co.uk", "ebay.ca", "ebay.de"],
        "steam": ["steampowered.com", "steamcommunity.com"]
    ]

    private static let scamWords = ["login", "signin", "secure", "verify", "account", "support", "update", "billing",
                                    "unlock", "confirm", "service", "help", "alert", "refund", "wallet", "auth"]

    private static let commonEndings: Set<String> = [
        "com", "net", "org", "edu", "gov", "io", "co", "us", "uk", "ca", "au", "de", "fr", "me", "info", "biz", "app",
        "dev", "xyz", "top", "online", "site", "shop", "store", "live", "ly", "gl", "gd", "in", "nz", "ie", "eu", "tv"
    ]

    private static let downloads: Set<String> = [
        "exe", "scr", "msi", "bat", "cmd", "js", "vbs", "jar", "apk", "dmg", "pkg", "iso", "zip", "rar",
        "7z", "ps1", "lnk", "hta", "wsf"
    ]

    private static func shownSite(_ text: String) -> String? {
        let t = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>()[]")))
        guard t.count <= 200, !t.contains(" "),
              let r = t.range(of: "^(https?://)?(www\\.)?([a-z0-9-]+(\\.[a-z0-9-]+)+)([/:?#].*)?$", options: .regularExpression)
        else { return nil }
        var host = String(t[r])
        if let s = host.range(of: "://") { host = String(host[s.upperBound...]) }
        host = String(host.prefix { !"/:?#".contains($0) })
        let ending = host.split(separator: ".").last.map(String.init) ?? ""
        guard t.hasPrefix("http") || t.hasPrefix("www.") || commonEndings.contains(ending) else { return nil }
        return site(host)
    }

    public static func localCheck(_ link: EmailLink, sender: String) -> LinkFinding? {
        let url = link.url
        guard var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let target = site(host)
        let senderSite = domain(of: sender).map(site) ?? ""
        func finding(_ risk: LinkRisk, _ reason: String) -> LinkFinding { LinkFinding(url: url, risk: risk, reason: reason) }

        if url.user != nil {
            return finding(.danger, "The address has a hidden part (an @ sign) that makes it look like it goes somewhere else.")
        }
        if isIP(host) {
            return finding(.danger, "It goes to a bare number address instead of a website name. Scammers do this to hide who they are.")
        }
        if let shown = shownSite(link.text), shown != target, !clickCounters.contains(target),
           !clickCounters.contains(site(host)), target != senderSite,
           !host.hasSuffix("." + shown), !(brands.values.contains { $0.contains(shown) && $0.contains(target) }) {
            let risk: LinkRisk = shown == senderSite ? .caution : .danger
            return finding(risk, "The link says it goes to \(shown), but it really goes to \(target).")
        }
        let words = host.split { $0 == "." || $0 == "-" }.map(String.init)
        let siteParts = target.split(separator: ".").map(String.init)
        for (brand, real) in brands where !real.contains(target) {
            if siteParts.first == brand && (siteParts.last?.count ?? 0) == 2 { continue }
            let named = words.contains(brand) || (brand.count >= 5 && words.contains { w in
                w != brand && w.hasPrefix(brand) && scamWords.contains { w.contains($0) }
            })
            if named {
                return finding(.danger, "It uses the name “\(brand)” but isn't \(brand)'s real website (it's \(target)).")
            }
        }
        if host.contains("xn--") {
            return finding(.danger, "The website name uses look-alike letters from another alphabet, so it can pretend to be a site you know.")
        }
        if shorteners.contains(target) || shorteners.contains(host) {
            return finding(.caution, "It's a shortened link, so you can't see where it really goes.")
        }
        let ext = url.pathExtension.lowercased()
        if downloads.contains(ext) {
            return finding(.caution, "It downloads a file (.\(ext)). Only open it if you were expecting this file.")
        }
        return nil
    }

    // MARK: Google Safe Browsing v5 helpers

    public static let threatWords: [String: String] = [
        "SOCIAL_ENGINEERING": "Google Safe Browsing lists it as a phishing site, made to trick you into giving passwords or payment details.",
        "MALWARE": "Google Safe Browsing lists it as a site that tries to install harmful software.",
        "UNWANTED_SOFTWARE": "Google Safe Browsing lists it as a site that pushes unwanted software.",
        "POTENTIALLY_HARMFUL_APPLICATION": "Google Safe Browsing lists it as offering harmful apps."
    ]

    public struct SBResponse: Decodable, Sendable {
        public struct Detail: Decodable, Sendable { public let threatType: String; public let attributes: [String]? }
        public struct Full: Decodable, Sendable { public let fullHash: String; public let fullHashDetails: [Detail]? }
        public let fullHashes: [Full]?
        public let cacheDuration: String?
    }

    public static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")) ?? s
    }

    public static func expressions(_ url: URL) -> [String] {
        guard var host = url.host?.lowercased() else { return [] }
        host = unescape(host).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        while host.contains("..") { host = host.replacingOccurrences(of: "..", with: ".") }
        guard !host.isEmpty else { return [] }
        let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let path = escape(cleanPath(unescape(comps?.percentEncodedPath ?? "/")))
        let query = comps?.percentEncodedQuery.map { escape(unescape($0)) }

        var hosts = [host]
        if !isIP(host) {
            let parts = Array(host.split(separator: ".").suffix(5))
            if parts.count > 1 {
                for i in 0..<(parts.count - 1) {
                    let h = parts[i...].joined(separator: ".")
                    if h != host && !hosts.contains(h) { hosts.append(h) }
                }
            }
        }
        var paths: [String] = []
        if let query { paths.append(path + "?" + query) }
        paths.append(path)
        if !paths.contains("/") { paths.append("/") }
        var segs = path.split(separator: "/").map(String.init)
        if !path.hasSuffix("/") && !segs.isEmpty { segs.removeLast() }
        var built = "/"
        for s in segs.prefix(3) {
            built += s + "/"
            if !paths.contains(built) { paths.append(built) }
        }
        var out: [String] = []
        for h in hosts.prefix(5) { for p in paths.prefix(6) { out.append(h + p) } }
        return out
    }

    private static func unescape(_ s: String) -> String {
        var cur = s
        for _ in 0..<5 {
            guard let next = cur.removingPercentEncoding, next != cur else { break }
            cur = next
        }
        return cur
    }

    private static func escape(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            if b <= 0x20 || b >= 0x7F || b == 0x23 || b == 0x25 { out += String(format: "%%%02X", b) }
            else { out.append(Character(Unicode.Scalar(b))) }
        }
        return out
    }

    private static func cleanPath(_ p: String) -> String {
        var parts: [String] = []
        let segs = p.split(separator: "/", omittingEmptySubsequences: true)
        for s in segs {
            if s == "." { continue }
            if s == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(String(s))
        }
        let trailing = p.hasSuffix("/") || segs.last == "." || segs.last == ".."
        var out = "/" + parts.joined(separator: "/")
        if trailing && !parts.isEmpty { out += "/" }
        return out
    }

    // MARK: Spamhaus DQS helpers

    public static func spamhausMeaning(_ code: Int) -> (LinkRisk, String)? {
        switch code {
        case 2: return (.caution, "Spamhaus lists this website as one used in spam.")
        case 4: return (.danger, "Spamhaus lists this website as a phishing site, made to steal passwords or payment details.")
        case 5: return (.danger, "Spamhaus lists this website as one that spreads harmful software.")
        case 6: return (.danger, "Spamhaus lists this website as one that controls hacked computers.")
        case 102, 103: return (.caution, "Spamhaus says scammers are misusing this real website to send people elsewhere.")
        case 104: return (.danger, "Spamhaus says this real website has been hacked to host a phishing page.")
        case 105, 106: return (.danger, "Spamhaus says this real website has been hacked to spread harmful software.")
        default: return nil
        }
    }

    /// IPv4 answers for a DNS name (none when not listed).
    public nonisolated static func lookUp(_ name: String) -> [UInt32]? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &res) == 0, let first = res else { return nil }
        defer { freeaddrinfo(first) }
        var out: [UInt32] = []
        var p: UnsafeMutablePointer<addrinfo>? = first
        while let a = p {
            if a.pointee.ai_family == AF_INET, let sa = a.pointee.ai_addr {
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    out.append(UInt32(bigEndian: $0.pointee.sin_addr.s_addr))
                }
            }
            p = a.pointee.ai_next
        }
        return out
    }
}

/// Stateful online-list cache (Google Safe Browsing v5 + Spamhaus DQS), shared by macOS and iOS.
@MainActor
public final class LinkGuardOnlineClient {
    public var sbProblem: String?
    public var shProblem: String?

    private var sbCache: [Data: (expires: Date, hits: [Data: String])] = [:]
    private var shCache: [String: (expires: Date, code: Int?)] = [:]

    public init() {}

    public func clearSafeBrowsingCache() { sbCache = [:] }
    public func clearSpamhausCache() { shCache = [:] }

    public func onlineCheck(_ urls: [URL], safeBrowsingKey: String, spamhausKey: String, quick: Bool = false) async -> [LinkFinding] {
        guard !urls.isEmpty else { return [] }
        async let a = safeBrowsing(urls, key: safeBrowsingKey)
        async let b = spamhaus(urls, key: spamhausKey, quick: quick)
        return await a + b
    }

    public func safeBrowsing(_ urls: [URL], key rawKey: String) async -> [LinkFinding] {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return [] }
        var hashes: [(URL, Data)] = []
        for u in Set(urls) {
            for e in LinkGuardCore.expressions(u) {
                hashes.append((u, Data(SHA256.hash(data: Data(e.utf8)))))
            }
        }
        let now = Date()
        var need = Set<Data>()
        for (_, h) in hashes {
            let p = Data(h.prefix(4))
            if let c = sbCache[p], c.expires > now { continue }
            need.insert(p)
        }
        if sbCache.count > 20_000 { sbCache = sbCache.filter { $0.value.expires > now } }
        let all = Array(need)
        for start in stride(from: 0, to: all.count, by: 500) {
            let chunk = Array(all[start..<min(start + 500, all.count)])
            guard await fetchSafeBrowsing(chunk, key: key) else { break }
        }
        var out: [LinkFinding] = []
        for (u, h) in hashes {
            if let threat = sbCache[Data(h.prefix(4))]?.hits[h], let words = LinkGuardCore.threatWords[threat] {
                out.append(LinkFinding(url: u, risk: .danger, reason: words))
            }
        }
        return out
    }

    private func fetchSafeBrowsing(_ prefixes: [Data], key: String) async -> Bool {
        var s = "https://safebrowsing.googleapis.com/v5/hashes:search?key=\(LinkGuardCore.enc(key))"
        for p in prefixes { s += "&hashPrefixes=" + LinkGuardCore.enc(p.base64EncodedString()) }
        guard let url = URL(string: s) else { return false }
        var req = URLRequest(url: url)
        req.setValue("PilotMail/5.2", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 8
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                sbProblem = code == 400 || code == 403
                    ? "Google didn't accept the Safe Browsing key. Check that it's copied fully and that the Safe Browsing API is turned on in your project."
                    : "Google Safe Browsing answered \(code)."
                return false
            }
            let r = try JSONDecoder().decode(LinkGuardCore.SBResponse.self, from: data)
            var hits: [Data: String] = [:]
            for f in r.fullHashes ?? [] {
                guard let full = Data(base64Encoded: f.fullHash) else { continue }
                for det in f.fullHashDetails ?? [] where LinkGuardCore.threatWords[det.threatType] != nil {
                    let attrs = det.attributes ?? []
                    if attrs.contains(where: { $0 != "" }) { continue }
                    hits[full] = det.threatType
                }
            }
            var seconds = Double((r.cacheDuration ?? "300s").dropLast()) ?? 300
            if hits.isEmpty { seconds = min(max(seconds, 1_800), 86_400) }
            let expires = Date().addingTimeInterval(seconds)
            for p in prefixes {
                sbCache[p] = (expires, hits.filter { $0.key.prefix(4) == p })
            }
            sbProblem = nil
            return true
        } catch {
            return false
        }
    }

    public func spamhaus(_ urls: [URL], key rawKey: String, quick: Bool = false) async -> [LinkFinding] {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return [] }
        var names: [URL: [String]] = [:]
        for u in urls {
            guard let h = u.host?.lowercased(), !LinkGuardCore.isIP(h) else { continue }
            let s = LinkGuardCore.site(h)
            names[u] = h == s ? [s] : [s, h]
        }
        let now = Date()
        let unknown = quick ? Set<String>() : Set(names.values.flatMap { $0 }).filter { (shCache[$0]?.expires ?? .distantPast) <= now }
        let zone = "\(key).dbl.dq.spamhaus.net"
        // (8.5.2) Void task group via allAtOnce to avoid Swift 6.4 Release miscompile.
        struct Answer: Sendable { let name: String; let codes: [UInt32]? }
        let answers: [Answer] = await allAtOnce(Array(unknown.prefix(40))) { n in
            let codes = await Task.detached { LinkGuardCore.lookUp("\(n).\(zone)") }.value
            return Answer(name: n, codes: codes)
        }
        for answer in answers {
            let n = answer.name, ips = answer.codes
            var code: Int?
            for ip in ips ?? [] {
                let a = ip >> 24, b = (ip >> 16) & 0xFF, c = (ip >> 8) & 0xFF, last = Int(ip & 0xFF)
                if a == 127 && b == 255 && c == 255 {
                    shProblem = "Spamhaus didn't accept the key (it answered 127.255.255.\(last)). Check it's copied fully."
                } else if a == 127 && b == 0 && c == 1 {
                    code = max(code ?? 0, last)
                }
            }
            shCache[n] = (now.addingTimeInterval(3_600), code)
            if shCache.count > LinkGuardCore.maxShCacheEntries {
                let toRemove = shCache.count - LinkGuardCore.maxShCacheEntries
                let oldest = shCache.sorted { $0.value.expires < $1.value.expires }.prefix(toRemove)
                for (k, _) in oldest { shCache[k] = nil }
            }
        }
        var out: [LinkFinding] = []
        for (u, ns) in names {
            for n in ns {
                guard let code = shCache[n]?.code, let (risk, words) = LinkGuardCore.spamhausMeaning(code) else { continue }
                out.append(LinkFinding(url: u, risk: risk, reason: words))
                break
            }
        }
        return out
    }

    public func testSafeBrowsing(key: String) async -> String {
        guard let u = URL(string: "http://malware.testing.google.test/testing/malware/") else { return "" }
        sbCache = [:]
        sbProblem = nil
        let found = await safeBrowsing([u], key: key)
        if let p = sbProblem { return p }
        return found.isEmpty ? "Google answered, so the key works." : "Working: it caught Google's test page."
    }

    public func testSpamhaus(key: String) async -> String {
        guard let u = URL(string: "http://dbltest.com/") else { return "" }
        shCache = [:]
        shProblem = nil
        let found = await spamhaus([u], key: key)
        if let p = shProblem { return p }
        return found.isEmpty ? "No answer from Spamhaus. The key may be new (it can take a little while) or mistyped." : "Working: it caught Spamhaus's test website."
    }
}

// Convenience free functions kept for backwards compatibility with callers.
public func extractLinks(from html: String) -> [EmailLink] { LinkGuardCore.links(in: html) }
public func localLinkCheck(_ link: EmailLink, sender: String) -> LinkFinding? { LinkGuardCore.localCheck(link, sender: sender) }
