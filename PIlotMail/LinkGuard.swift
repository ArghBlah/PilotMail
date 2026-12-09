import SwiftUI
import AppKit
import CryptoKit

// MARK: - Scam-link warnings (macOS UI & wrapper over LinkGuardCore)
//
// Core link extraction, local heuristics, Google Safe Browsing v5, and Spamhaus DQS live in LinkGuardCore.swift
// so both macOS and iOS share the exact same phishing-detection engine.

@MainActor @Observable
final class LinkGuard {
    static let shared = LinkGuard()
    private let d = UserDefaults.standard
    @ObservationIgnored private let online = LinkGuardOnlineClient()

    var enabled: Bool { didSet { d.set(enabled, forKey: "linkGuardOn"); findings = [:] } }
    // (8.6) The two online-check keys live in the Keychain, like your sign-ins, instead of in settings.
    var safeBrowsingKey: String { didSet { Self.store(safeBrowsingKey, as: LinkGuardCore.sbKeychainItem); sbProblem = nil } }
    var spamhausKey: String { didSet { Self.store(spamhausKey, as: LinkGuardCore.shKeychainItem); shProblem = nil } }
    /// Warnings found in each opened email, by message id.
    private(set) var findings: [String: [LinkFinding]] = [:]
    var sbProblem: String?
    var shProblem: String?

    @ObservationIgnored private var scanning: Set<String> = []
    @ObservationIgnored private var findingOrder: [String] = []

    private init() {
        enabled = d.object(forKey: "linkGuardOn") as? Bool ?? true
        safeBrowsingKey = Self.load(LinkGuardCore.sbKeychainItem, oldSetting: "safeBrowsingKey")
        spamhausKey = Self.load(LinkGuardCore.shKeychainItem, oldSetting: "spamhausDQSKey")
    }

    private static func load(_ item: String, oldSetting: String) -> String {
        let d = UserDefaults.standard
        if let old = d.string(forKey: oldSetting) {
            if !old.isEmpty, Keychain.load(item) == nil { store(old, as: item) }
            if Keychain.load(item) != nil || old.isEmpty { d.removeObject(forKey: oldSetting) }
        }
        return Keychain.load(item) ?? ""
    }

    private static func store(_ key: String, as item: String) {
        if key.isEmpty { Keychain.delete(item) }
        else if !Keychain.save(key, for: item) {
            ProblemLog.shared.note("Keychain", "Couldn't save a link-check key in the Keychain. Try pasting it again.")
        }
    }

    // MARK: Scanning an email

    func scan(_ m: MailMessage) async {
        guard enabled, findings[m.id] == nil, !scanning.contains(m.id) else { return }
        scanning.insert(m.id)
        defer { scanning.remove(m.id) }
        let links = LinkGuardCore.links(in: m.html)
        let sender = MIME.address(m.from).lowercased()
        if findings.count > 300 {
            let drop = findingOrder.count - 200
            if drop > 0 {
                for old in findingOrder.prefix(drop) { findings[old] = nil }
                findingOrder.removeFirst(drop)
            }
        }
        findingOrder.append(m.id)
        guard !links.isEmpty else { findings[m.id] = []; return }
        let local = links.compactMap { LinkGuardCore.localCheck($0, sender: sender) }
        findings[m.id] = LinkGuardCore.tidy(local)
        let onlineFindings = await onlineCheck(links.map(\.url))
        if !onlineFindings.isEmpty { findings[m.id] = LinkGuardCore.tidy(local + onlineFindings) }
    }

    func dangers(_ messageID: String) -> [LinkFinding] {
        (findings[messageID] ?? []).filter { $0.risk == .danger }
    }

    // MARK: Clicking a link

    func open(_ url: URL, html: String, sender: String) {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            if scheme == "mailto" { NSWorkspace.shared.open(url) }
            return
        }
        guard enabled else { NSWorkspace.shared.open(url); return }
        Task { @MainActor in
            let from = MIME.address(sender).lowercased()
            let text = LinkGuardCore.links(in: html).first { $0.url.absoluteString == url.absoluteString }?.text ?? ""
            var worst = LinkGuardCore.localCheck(EmailLink(url: url, text: text), sender: from)
            let onlineFindings = await withTaskGroup(of: [LinkFinding]?.self) { group -> [LinkFinding] in
                group.addTask { await self.onlineCheck([url], quick: true) }
                group.addTask { try? await Task.sleep(for: .seconds(3)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first ?? []
            }
            for f in onlineFindings where f.risk > (worst?.risk ?? .none) { worst = f }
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

    // MARK: Delegated helpers & online lists

    static func links(in html: String) -> [EmailLink] { LinkGuardCore.links(in: html) }
    static func site(_ host: String) -> String { LinkGuardCore.site(host) }
    static func isIP(_ host: String) -> Bool { LinkGuardCore.isIP(host) }
    static func localCheck(_ link: EmailLink, sender: String) -> LinkFinding? { LinkGuardCore.localCheck(link, sender: sender) }
    static func expressions(_ url: URL) -> [String] { LinkGuardCore.expressions(url) }

    func onlineCheck(_ urls: [URL], quick: Bool = false) async -> [LinkFinding] {
        let res = await online.onlineCheck(urls, safeBrowsingKey: safeBrowsingKey, spamhausKey: spamhausKey, quick: quick)
        sbProblem = online.sbProblem
        shProblem = online.shProblem
        return res
    }

    func testSafeBrowsing() async -> String {
        let res = await online.testSafeBrowsing(key: safeBrowsingKey)
        sbProblem = online.sbProblem
        return res
    }

    func testSpamhaus() async -> String {
        let res = await online.testSpamhaus(key: spamhausKey)
        shProblem = online.shProblem
        return res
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
                    if let r = sbResult ?? guardian.sbProblem {
                        Text(r).font(.caption).foregroundStyle(r.hasPrefix("Working") || r.hasPrefix("Google answered") ? Color.green : Color.orange)
                    }
                }
            }
        }
    }
}
