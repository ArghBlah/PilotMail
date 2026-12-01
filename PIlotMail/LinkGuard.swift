import SwiftUI
import AppKit
import CryptoKit

// MARK: - Scam-link warnings (5.2)
//
// Every link in an email you open is checked three ways:
// 1. Right here on your Mac, always: links whose words name one website but go to another, look-alike
//    letters, bare number addresses, fake "paypal-secure-login" style names, hidden destinations
//    (shortened links, an @ in the address) and file downloads.
// 2. Google Safe Browsing (free, optional; needs a key from your Google Cloud project): the list of
//    phishing and malware pages Chrome and Safari use. Only the first 4 bytes of a scrambled (hashed)
//    version of each link are sent, so Google doesn't learn which links you got.
// 3. Spamhaus's Domain Blocklist (free, optional; needs a free Spamhaus key): websites known for
//    phishing, malware and spam. Only website names are looked up. (6.0) Taken out of Settings: its free
//    accounts are only for people running their own mail server. The check stays here, unused without a key.
//
// Dangerous links get a red warning above the email, and clicking one asks before opening it.

struct EmailLink: Hashable {
    let url: URL
    let text: String
}

enum LinkRisk: Int, Comparable {
    case none, caution, danger
    static func < (a: LinkRisk, b: LinkRisk) -> Bool { a.rawValue < b.rawValue }
}

struct LinkFinding: Identifiable, Hashable {
    var id: String { url.absoluteString + "|" + reason }
    let url: URL
    let risk: LinkRisk
    let reason: String
    var host: String { url.host?.lowercased() ?? url.absoluteString }
}

@MainActor @Observable
final class LinkGuard {
    static let shared = LinkGuard()
    private let d = UserDefaults.standard

    var enabled: Bool { didSet { d.set(enabled, forKey: "linkGuardOn"); findings = [:] } }
    // (8.6) The two online-check keys live in the Keychain, like your sign-ins, instead of in settings:
    // settings are copied to iCloud and into backup files, and keys shouldn't be.
    var safeBrowsingKey: String { didSet { Self.store(safeBrowsingKey, as: Self.sbItem); sbProblem = nil } }
    var spamhausKey: String { didSet { Self.store(spamhausKey, as: Self.shItem); shProblem = nil } }
    /// Warnings found in each opened email, by message id.
    private(set) var findings: [String: [LinkFinding]] = [:]
    var sbProblem: String?
    var shProblem: String?

    @ObservationIgnored private var sbCache: [Data: (expires: Date, hits: [Data: String])] = [:]
    @ObservationIgnored private var shCache: [String: (expires: Date, code: Int?)] = [:]
    @ObservationIgnored private var scanning: Set<String> = []
    private static let maxShCacheEntries = 10_000

    private init() {
        enabled = d.object(forKey: "linkGuardOn") as? Bool ?? true
        safeBrowsingKey = Self.load(Self.sbItem, oldSetting: "safeBrowsingKey")
        spamhausKey = Self.load(Self.shItem, oldSetting: "spamhausDQSKey")
    }

    private static let sbItem = "PilotMail.safeBrowsingKey"
    private static let shItem = "PilotMail.spamhausKey"

    /// From the Keychain. A key still in the old place (settings, before 8.6) moves to the Keychain once.
    private static func load(_ item: String, oldSetting: String) -> String {
        let d = UserDefaults.standard
        if let old = d.string(forKey: oldSetting) {
            if !old.isEmpty, Keychain.load(item) == nil { store(old, as: item) }
            if Keychain.load(item) != nil || old.isEmpty { d.removeObject(forKey: oldSetting) }   // only once it's safely moved
        }
        return Keychain.load(item) ?? ""
    }

    private static func store(_ key: String, as item: String) {
        if key.isEmpty { Keychain.delete(item) }
        else if !Keychain.save(key, for: item) { ProblemLog.shared.note("Keychain", "Couldn't save a link-check key in the Keychain. Try pasting it again.") }
    }

    // MARK: Scanning an email

    /// Checks every link in an email when you open it. Local checks show up at once; online ones a moment later.
    /// (8.3) The order emails were checked in, oldest first, so the oldest are forgotten first.
    @ObservationIgnored private var findingOrder: [String] = []

    func scan(_ m: MailMessage) async {
        guard enabled, findings[m.id] == nil, !scanning.contains(m.id) else { return }
        scanning.insert(m.id)
        defer { scanning.remove(m.id) }
        let links = Self.links(in: m.html)
        let sender = MIME.address(m.from).lowercased()
        // (8.3) Full: forget the emails checked longest ago, rather than everything at once.
        if findings.count > 300 {
            let drop = findingOrder.count - 200
            if drop > 0 {
                for old in findingOrder.prefix(drop) { findings[old] = nil }
                findingOrder.removeFirst(drop)
            }
        }
        findingOrder.append(m.id)
        guard !links.isEmpty else { findings[m.id] = []; return }
        let local = links.compactMap { Self.localCheck($0, sender: sender) }
        findings[m.id] = Self.tidy(local)
        let online = await onlineCheck(links.map(\.url))
        if !online.isEmpty { findings[m.id] = Self.tidy(local + online) }
    }

    func dangers(_ messageID: String) -> [LinkFinding] {
        (findings[messageID] ?? []).filter { $0.risk == .danger }
    }

    /// One warning per link, worst first.
    private static func tidy(_ list: [LinkFinding]) -> [LinkFinding] {
        var best: [URL: LinkFinding] = [:]
        for f in list where f.risk > .none {
            if let b = best[f.url], b.risk >= f.risk { continue }
            best[f.url] = f
        }
        return best.values.sorted { $0.risk != $1.risk ? $0.risk > $1.risk : $0.host < $1.host }
    }

    // MARK: Clicking a link

    /// Opens a clicked link in your browser, asking first if it looks dangerous (or, from someone you
    /// don't know, if it's hiding where it goes).
    func open(_ url: URL, html: String, sender: String) {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            if scheme == "mailto" { NSWorkspace.shared.open(url) }
            return
        }
        guard enabled else { NSWorkspace.shared.open(url); return }
        Task { @MainActor in
            let from = MIME.address(sender).lowercased()
            let text = Self.links(in: html).first { $0.url.absoluteString == url.absoluteString }?.text ?? ""
            var worst = Self.localCheck(EmailLink(url: url, text: text), sender: from)
            // At most 3 seconds for the online lists (usually already checked when the email opened).
            let online = await withTaskGroup(of: [LinkFinding]?.self) { group -> [LinkFinding] in
                group.addTask { await self.onlineCheck([url], quick: true) }
                group.addTask { try? await Task.sleep(for: .seconds(3)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first ?? []
            }
            for f in online where f.risk > (worst?.risk ?? .none) { worst = f }
            guard let f = worst, f.risk == .danger || (f.risk == .caution && !Self.knownSender(from)) else {
                NSWorkspace.shared.open(url)
                return
            }
            try? await Task.sleep(for: .milliseconds(50))
            let alert = NSAlert()
            alert.alertStyle = f.risk == .danger ? .critical : .warning
            alert.messageText = f.risk == .danger ? "This link might be a scam" : "Check this link before you open it"
            alert.informativeText = "\(f.reason)\n\nIt really goes to: \(f.host)\n\n"
                + (f.risk == .danger
                   ? "If this email is about an account, a payment or a delivery, go to the company's website yourself instead of using the link."
                   : "Open it only if you were expecting it.")
            if f.risk == .danger {
                alert.addButton(withTitle: "Don't Open")
                alert.addButton(withTitle: "Open Anyway")
                if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
            } else {
                alert.addButton(withTitle: "Open Link")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
            }
        }
    }

    private static func knownSender(_ a: String) -> Bool {
        SenderRules.shared.isAllowed(a) || CalmMail.shared.isVIPSender(a) || ContactBook.shared.hasWritten(to: a)
    }

    // MARK: Finding the links

    private static let anchor: NSRegularExpression = {
        do { return try NSRegularExpression(
            pattern: "<a\\b[^>]*?\\bhref\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))[^>]*>(.*?)</a\\s*>",
            options: [.caseInsensitive, .dotMatchesLineSeparators])
        } catch { fatalError("Invalid anchor regex: \(error)") }
    }()
    private static let tag: NSRegularExpression = {
        do { return try NSRegularExpression(pattern: "<[^>]+>") }
        catch { fatalError("Invalid tag regex: \(error)") }
    }()

    /// The web links in an email, with the words shown for each (first 300).
    static func links(in html: String) -> [EmailLink] {
        let ns = html as NSString
        var out: [EmailLink] = []
        var seen = Set<String>()
        for m in anchor.matches(in: html, range: NSRange(location: 0, length: ns.length)).prefix(300) {
            var href = ""
            for g in 1...3 where m.range(at: g).location != NSNotFound { href = ns.substring(with: m.range(at: g)); break }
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
        return s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&#38;", with: "&")
            .replacingOccurrences(of: "&nbsp;", with: " ").replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'").replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">").replacingOccurrences(of: "&#x2F;", with: "/")
    }

    // MARK: Website names

    private static let twoPartEndings: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "me.uk", "com.au", "net.au", "org.au", "co.nz", "co.jp", "co.kr",
        "com.br", "com.mx", "co.in", "co.za", "com.cn", "com.tw", "com.sg", "com.hk", "com.tr", "co.il", "com.ar"
    ]

    /// The website a host belongs to: mail.news.example.com → example.com, shop.example.co.uk → example.co.uk.
    static func site(_ host: String) -> String {
        let parts = host.lowercased().split(separator: ".").map(String.init)
        guard parts.count > 2 else { return parts.joined(separator: ".") }
        let lastTwo = parts.suffix(2).joined(separator: ".")
        return twoPartEndings.contains(lastTwo) ? parts.suffix(3).joined(separator: ".") : lastTwo
    }

    static func isIP(_ host: String) -> Bool {
        host.contains(":") || host.range(of: "^[0-9]+(\\.[0-9]+){3}$", options: .regularExpression) != nil
            || host.range(of: "^[0-9]+$", options: .regularExpression) != nil
    }

    // MARK: Checks on your Mac

    /// Services that pass links through their own address to count clicks, so the words and the
    /// address legitimately differ.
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

    /// Companies scammers pretend to be most, and their real websites.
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

    /// A website name the link's words show, if the words look like an address ("www.paypal.com/login").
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

    static func localCheck(_ link: EmailLink, sender: String) -> LinkFinding? {
        let url = link.url
        guard var host = url.host?.lowercased(), !host.isEmpty else { return nil }
        host = host.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        let target = site(host)
        let senderSite = SenderRules.domain(of: sender).map(site) ?? ""
        func finding(_ risk: LinkRisk, _ reason: String) -> LinkFinding { LinkFinding(url: url, risk: risk, reason: reason) }

        if url.user != nil {
            return finding(.danger, "The address has a hidden part (an @ sign) that makes it look like it goes somewhere else.")
        }
        if isIP(host) {
            return finding(.danger, "It goes to a bare number address instead of a website name. Scammers do this to hide who they are.")
        }
        // The words show one website, the link goes to another.
        if let shown = shownSite(link.text), shown != target, !clickCounters.contains(target),
           !clickCounters.contains(site(host)), target != senderSite,
           !host.hasSuffix("." + shown), !(brands.values.contains { $0.contains(shown) && $0.contains(target) }) {
            let risk: LinkRisk = shown == senderSite ? .caution : .danger
            return finding(risk, "The link says it goes to \(shown), but it really goes to \(target).")
        }
        // A company's name in a website that isn't the company's.
        let words = host.split { $0 == "." || $0 == "-" }.map(String.init)
        let siteParts = target.split(separator: ".").map(String.init)
        for (brand, real) in brands where !real.contains(target) {
            // The company's own country sites (google.de, ebay.fr) are fine.
            if siteParts.first == brand && (siteParts.last?.count ?? 0) == 2 { continue }
            // "paypal-login.example", or "paypalsecure.example" (names of 5+ letters only: "irs" or "ups"
            // turn up inside too many ordinary words).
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

    // MARK: Online lists

    /// `quick`: Spamhaus answers only from memory (a DNS lookup can't be cut short when you click).
    func onlineCheck(_ urls: [URL], quick: Bool = false) async -> [LinkFinding] {
        guard !urls.isEmpty else { return [] }
        async let a = safeBrowsing(urls)
        async let b = spamhaus(urls, quick: quick)
        return await a + b
    }

    // Google Safe Browsing (v5, hash prefixes)

    private static let threatWords: [String: String] = [
        "SOCIAL_ENGINEERING": "Google Safe Browsing lists it as a phishing site, made to trick you into giving passwords or payment details.",
        "MALWARE": "Google Safe Browsing lists it as a site that tries to install harmful software.",
        "UNWANTED_SOFTWARE": "Google Safe Browsing lists it as a site that pushes unwanted software.",
        "POTENTIALLY_HARMFUL_APPLICATION": "Google Safe Browsing lists it as offering harmful apps."
    ]

    private struct SBResponse: Decodable {
        struct Detail: Decodable { let threatType: String; let attributes: [String]? }
        struct Full: Decodable { let fullHash: String; let fullHashDetails: [Detail]? }
        let fullHashes: [Full]?
        let cacheDuration: String?
    }

    private func safeBrowsing(_ urls: [URL]) async -> [LinkFinding] {
        let key = safeBrowsingKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return [] }
        var hashes: [(URL, Data)] = []
        for u in Set(urls) { for e in Self.expressions(u) { hashes.append((u, Data(SHA256.hash(data: Data(e.utf8))))) } }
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
            if let threat = sbCache[Data(h.prefix(4))]?.hits[h], let words = Self.threatWords[threat] {
                out.append(LinkFinding(url: u, risk: .danger, reason: words))
            }
        }
        return out
    }

    private static func enc(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.")) ?? s
    }

    /// Asks Google about some hash prefixes and remembers the answer for as long as Google says.
    private func fetchSafeBrowsing(_ prefixes: [Data], key: String) async -> Bool {
        var s = "https://safebrowsing.googleapis.com/v5/hashes:search?key=\(Self.enc(key))"
        for p in prefixes { s += "&hashPrefixes=" + Self.enc(p.base64EncodedString()) }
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
            let r = try JSONDecoder().decode(SBResponse.self, from: data)
            var hits: [Data: String] = [:]
            for f in r.fullHashes ?? [] {
                guard let full = Data(base64Encoded: f.fullHash) else { continue }
                for det in f.fullHashDetails ?? [] where Self.threatWords[det.threatType] != nil {
                    let attrs = det.attributes ?? []
                    if attrs.contains(where: { $0 != "" }) { continue }     // CANARY, FRAME_ONLY or unknown: not for warnings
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
            return false        // offline: no online warning this time
        }
    }

    /// The strings Safe Browsing hashes for a link: the website name and a few shorter versions of it,
    /// times the page address and a few shorter versions of that.
    static func expressions(_ url: URL) -> [String] {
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

    // Spamhaus Domain Blocklist (DQS)

    private func spamhaus(_ urls: [URL], quick: Bool = false) async -> [LinkFinding] {
        let key = spamhausKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return [] }
        var names: [URL: [String]] = [:]
        for u in urls {
            guard let h = u.host?.lowercased(), !Self.isIP(h) else { continue }
            let s = Self.site(h)
            names[u] = h == s ? [s] : [s, h]
        }
        let now = Date()
        let unknown = quick ? Set<String>() : Set(names.values.flatMap { $0 }).filter { (shCache[$0]?.expires ?? .distantPast) <= now }
        let zone = "\(key).dbl.dq.spamhaus.net"
        // (8.5.2) Each job stores its own answer (see allAtOnce), to avoid a Swift bug in archived builds.
        struct Answer: Sendable { let name: String; let codes: [UInt32]? }
        let answers: [Answer] = await allAtOnce(Array(unknown.prefix(40))) { n in
            let codes = await Task.detached { Self.lookUp("\(n).\(zone)") }.value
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
            // Prune if cache grows too large (keep most recent).
            if shCache.count > Self.maxShCacheEntries {
                let toRemove = shCache.count - Self.maxShCacheEntries
                let oldest = shCache.sorted { $0.value.expires < $1.value.expires }.prefix(toRemove)
                for (key, _) in oldest { shCache[key] = nil }
            }
        }
        var out: [LinkFinding] = []
        for (u, ns) in names {
            for n in ns {
                guard let code = shCache[n]?.code, let (risk, words) = Self.spamhausMeaning(code) else { continue }
                out.append(LinkFinding(url: u, risk: risk, reason: words))
                break
            }
        }
        return out
    }

    private static func spamhausMeaning(_ code: Int) -> (LinkRisk, String)? {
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

    /// The IPv4 answers for a DNS name (none when it isn't listed).
    nonisolated static func lookUp(_ name: String) -> [UInt32]? {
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
                sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { out.append(UInt32(bigEndian: $0.pointee.sin_addr.s_addr)) }
            }
            p = a.pointee.ai_next
        }
        return out
    }

    // MARK: Testing the keys

    /// Asks Google about its own test page. Returns what to show.
    func testSafeBrowsing() async -> String {
        guard let u = URL(string: "http://malware.testing.google.test/testing/malware/") else { return "" }
        sbCache = [:]
        let found = await safeBrowsing([u])
        if let p = sbProblem { return p }
        return found.isEmpty ? "Google answered, so the key works." : "Working: it caught Google's test page."
    }

    /// Looks up Spamhaus's test website, which is always listed.
    func testSpamhaus() async -> String {
        guard let u = URL(string: "http://dbltest.com/") else { return "" }
        shCache = [:]
        let found = await spamhaus([u])
        if let p = shProblem { return p }
        return found.isEmpty ? "No answer from Spamhaus. The key may be new (it can take a little while) or mistyped." : "Working: it caught Spamhaus's test website."
    }
}

// MARK: - Warning above an email

struct LinkWarningBanner: View {
    let message: MailMessage
    @State private var guardian = LinkGuard.shared
    @State private var showAll = false

    var body: some View {
        let list = guardian.dangers(message.id)
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label(list.count == 1 ? "Careful: a link in this email looks like a scam"
                                      : "Careful: \(list.count) links in this email look like scams",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.callout.bold()).foregroundStyle(.red)
                ForEach(showAll ? list : Array(list.prefix(2))) { f in
                    Text("• \(f.reason) (\(f.host))").font(.caption)
                }
                HStack {
                    Text("Pilot Mail will ask before opening it. For anything about an account, payment or delivery, go to the company's website yourself.")
                        .font(.caption).foregroundStyle(.secondary)
                    if list.count > 2 && !showAll {
                        Button("Show all") { showAll = true }.controlSize(.small)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.3)))
        }
    }
}

// MARK: - Settings → Blocked & Allowed → Scam links

struct LinkGuardSection: View {
    @State private var guardian = LinkGuard.shared
    @State private var sbResult: String?
    @State private var testing = false

    var body: some View {
        @Bindable var guardian = guardian
        Section("Scam-link warnings") {
            Toggle("Warn me about links that look like scams", isOn: $guardian.enabled)
            Text("Checks every link in the emails you open. Always on: links whose words show one website but go to another, fake company names, look-alike letters and hidden destinations. Add the free Google key below to also check against the list of known scam websites that Chrome and Safari use.")
                .font(.caption).foregroundStyle(.secondary)
            if guardian.enabled {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Google Safe Browsing key (recommended)").font(.callout.bold())
                    Text("The list Chrome and Safari use. Free; the key comes from the same Google Cloud project you used for signing in. Only scrambled fragments of links are sent.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("", text: $guardian.safeBrowsingKey, prompt: Text("Paste the API key"))
                            .textFieldStyle(.roundedBorder)
                        Button("Test") {
                            testing = true
                            Task { sbResult = await guardian.testSafeBrowsing(); testing = false }
                        }
                        .disabled(guardian.safeBrowsingKey.isEmpty || testing)
                    }
                    if let r = sbResult ?? guardian.sbProblem { Text(r).font(.caption).foregroundStyle(r.hasPrefix("Working") || r.hasPrefix("Google answered") ? Color.green : Color.orange) }
                }
            }
        }
    }
}
