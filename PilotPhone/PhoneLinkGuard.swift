import Foundation
import SwiftUI
import UIKit

// MARK: - iOS Link Guard (full parity with macOS, backed by LinkGuardCore)

/// Request shown as a native iOS alert when the user taps a dangerous or suspicious link.
struct PhoneLinkAlert: Identifiable {
    let id = UUID()
    let url: URL
    let finding: LinkFinding
}

@MainActor @Observable
final class PhoneLinkGuard {
    static let shared = PhoneLinkGuard()
    private let d = UserDefaults.standard
    @ObservationIgnored private let online = LinkGuardOnlineClient()

    var enabled: Bool { didSet { d.set(enabled, forKey: "linkGuardOn"); findings = [:] } }
    var safeBrowsingKey: String { didSet { Self.store(safeBrowsingKey, as: LinkGuardCore.sbKeychainItem); sbProblem = nil } }
    var spamhausKey: String { didSet { Self.store(spamhausKey, as: LinkGuardCore.shKeychainItem); shProblem = nil } }

    private(set) var findings: [String: [LinkFinding]] = [:]
    var pendingAlert: PhoneLinkAlert?
    var sbProblem: String?
    var shProblem: String?
    var keychainProblem: String?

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
            if !old.isEmpty, Keychain.load(item) == nil { _ = Keychain.save(old, for: item) }
            if Keychain.load(item) != nil || old.isEmpty { d.removeObject(forKey: oldSetting) }
        }
        return Keychain.load(item) ?? ""
    }

    private static func store(_ key: String, as item: String) {
        if key.isEmpty {
            Keychain.delete(item)
            PhoneLinkGuard.shared.keychainProblem = nil
        } else if !Keychain.save(key, for: item) {
            PhoneLinkGuard.shared.keychainProblem = "Couldn't save the API key in Keychain. Try pasting it again."
        } else {
            PhoneLinkGuard.shared.keychainProblem = nil
        }
    }

    // MARK: Scanning an email

    func scan(_ m: MailMessage) async {
        guard enabled, !m.id.isEmpty, findings[m.id] == nil, !scanning.contains(m.id) else { return }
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
        if !onlineFindings.isEmpty {
            findings[m.id] = LinkGuardCore.tidy(local + onlineFindings)
        }
    }

    func dangers(_ messageID: String) -> [LinkFinding] {
        (findings[messageID] ?? []).filter { $0.risk == .danger }
    }

    // MARK: Clicking a link

    func open(_ url: URL, html: String, sender: String, sentTo: Set<String> = []) {
        let scheme = url.scheme?.lowercased() ?? ""
        guard scheme == "http" || scheme == "https" else {
            if scheme == "mailto" || scheme == "tel" { UIApplication.shared.open(url) }
            return
        }
        guard enabled else { UIApplication.shared.open(url); return }

        Task { @MainActor in
            let from = MIME.address(sender).lowercased()
            let text = LinkGuardCore.links(in: html).first { $0.url.absoluteString == url.absoluteString }?.text ?? ""
            var worst = LinkGuardCore.localCheck(EmailLink(url: url, text: text), sender: from)

            // At most 3 seconds for online lists (usually already cached from scan)
            let onlineFindings = await withTaskGroup(of: [LinkFinding]?.self) { group -> [LinkFinding] in
                group.addTask { await self.onlineCheck([url], quick: true) }
                group.addTask { try? await Task.sleep(for: .seconds(3)); return nil }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first ?? []
            }
            for f in onlineFindings where f.risk > (worst?.risk ?? .none) { worst = f }

            guard let f = worst,
                  f.risk == .danger || (f.risk == .caution && !Self.knownSender(from, sentTo: sentTo)) else {
                await UIApplication.shared.open(url)
                return
            }
            pendingAlert = PhoneLinkAlert(url: url, finding: f)
        }
    }

    func confirmOpen(_ alert: PhoneLinkAlert) {
        pendingAlert = nil
        UIApplication.shared.open(alert.url)
    }

    private static func knownSender(_ address: String, sentTo: Set<String>) -> Bool {
        let a = address.lowercased()
        guard !a.isEmpty else { return false }
        let calm = PhoneCalm.shared
        return calm.isAllowed(a) || calm.isVIPSender(a) || calm.wroteTo.contains(a) || sentTo.contains(a)
    }

    // MARK: Online checks & key tests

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
}

// MARK: - Warning banner above an email on iOS

struct PhoneLinkWarnings: View {
    let messageID: String
    @State private var linkGuard = PhoneLinkGuard.shared
    @State private var showAll = false

    var body: some View {
        let dangers = linkGuard.dangers(messageID)
        if !dangers.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label(dangers.count == 1 ? "Careful: a link in this email looks like a scam"
                                         : "Careful: \(dangers.count) links in this email look like scams",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.red)
                ForEach(showAll ? dangers : Array(dangers.prefix(2))) { f in
                    Text("• \(f.reason) (\(f.host))")
                        .font(.caption)
                }
                HStack {
                    Text("Pilot Mail will ask before opening it.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    if dangers.count > 2 && !showAll {
                        Button("Show all") { showAll = true }
                            .font(.caption)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.red.opacity(0.3)))
        }
    }
}

// MARK: - Settings → Safety & Privacy (LinkGuard + SpamFilter)

struct PhoneSafetySettings: View {
    @Environment(PhoneModel.self) private var model
    @Bindable private var guardian = PhoneLinkGuard.shared
    @State private var sbResult: String?
    @State private var testing = false

    var body: some View {
        Form {
            Section {
                Toggle("Warn about links that look like scams", isOn: $guardian.enabled)
                if guardian.enabled {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Google Safe Browsing key (optional)")
                            .font(.subheadline.weight(.medium))
                        TextField("Paste API key", text: $guardian.safeBrowsingKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HStack {
                            Button(testing ? "Testing…" : "Test Key") {
                                testing = true
                                Task { sbResult = await guardian.testSafeBrowsing(); testing = false }
                            }
                            .disabled(guardian.safeBrowsingKey.isEmpty || testing)
                            if !guardian.safeBrowsingKey.isEmpty {
                                Spacer()
                                Button("Clear", role: .destructive) {
                                    guardian.safeBrowsingKey = ""
                                    sbResult = nil
                                }
                            }
                        }
                        if let p = guardian.keychainProblem {
                            Text(p).font(.caption).foregroundStyle(.red)
                        }
                        if let r = sbResult ?? guardian.sbProblem {
                            Text(r)
                                .font(.caption)
                                .foregroundStyle(r.hasPrefix("Working") || r.hasPrefix("Google answered") ? Color.green : Color.orange)
                        }
                    }
                }
            } header: {
                Text("Scam-link warnings")
            } footer: {
                Text("Checks every link when you open an email: mismatched domains, fake brand names, look-alike letters, shorteners, and executable downloads. Adding a free Google Safe Browsing key also checks Chrome and Safari's known phishing list using scrambled hash prefixes.")
            }

            PhoneSpamSettingsSection()
        }
        .navigationTitle("Safety & Privacy")
        .navigationBarTitleDisplayMode(.inline)
    }
}
