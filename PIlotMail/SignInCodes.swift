import SwiftUI
import AppKit

// MARK: - Sign-in codes (6.1)
//
// When a website emails you a code ("Your verification code is 428913"), Pilot Mail spots it as the email
// arrives, puts it on the clipboard and shows a notification, so you can go straight back to the browser and
// press ⌘V. (Safari's own "fill in the code from Mail" only works with Apple's Mail app; macOS doesn't let
// other apps offer codes there.)
//
// - Only new, unread emails from the last 10 minutes, and only the newest code if several arrive at once.
// - It needs a code word nearby ("code", "passcode", "OTP", "PIN"): the number closest after it wins.
//   Prices, years, times, phone numbers and order numbers far from the code word are ignored.
// - Looks at the subject and preview first; if those mention a code but don't show it, it reads the email.
// - The clipboard copy is marked "concealed", so clipboard-history apps that respect that skip it, and it's
//   wiped after 2 minutes if you haven't copied something else since.
// - Gmail is checked every 30 seconds (iCloud says the moment mail arrives) so codes don't keep you waiting.
// Settings → Capture → Keep it ready.

@MainActor
final class SignInCodes {
    static let shared = SignInCodes()

    static let enabledKey = "catchSignInCodes"
    static let fastKey = "fastGmailChecks"
    static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    static var fastGmail: Bool { UserDefaults.standard.object(forKey: fastKey) as? Bool ?? true }

    private var seen: Set<String> = []                // "account|thread#count" already looked at
    private var clearTask: Task<Void, Never>?

    /// Looks at conversations that are new since `before` (each check's list of "id#count").
    func scan(_ model: AppModel, before: Set<String>) async {
        guard Self.enabled else { return }
        let now = Date()
        let fresh = model.inboxThreads.filter { t in
            let key = "\(t.id)#\(t.messageCount)"
            return t.unread && !t.lastFromMe && now.timeIntervalSince(t.date) < 600
                && !before.contains(key) && !seen.contains(key)
        }
        .sorted { $0.date > $1.date }
        for t in fresh { seen.insert("\(t.id)#\(t.messageCount)") }

        for t in fresh {
            var code = Self.find(in: "\(t.subject)\n\(t.snippet)")
            if code == nil, Self.mentionsCode("\(t.subject)\n\(t.snippet)"),
               let msgs = try? await model.mail(t.account)?.messages(threadID: t.threadID), let last = msgs.last {
                code = Self.find(in: "\(last.subject)\n\(MIME.plainText(last.html))")
            }
            if let code {
                deliver(code, from: t.from.isEmpty ? t.fromAddress : t.from)
                return
            }
        }
    }

    private func deliver(_ code: String, from sender: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(code, forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let count = pb.changeCount
        Notifier.now(title: "\(code) copied", body: "Sign-in code from \(sender). Press ⌘V to paste it.", level: .normal, group: .mail)
        clearTask?.cancel()
        clearTask = Task {
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled else { return }
            if pb.changeCount == count { pb.clearContents() }      // still the code: wipe it
        }
    }

    // MARK: Finding the code

    private static let codeWord = try? NSRegularExpression(
        pattern: "\\b(code|codes|passcode|pass code|otp|pin|código|codice|kode)\\b", options: .caseInsensitive)

    /// A number of 4–8 digits (or 123-456 / 123 456), not part of a price, date, time, phone number or decimal.
    private static let number = try? NSRegularExpression(
        pattern: "(?<![\\d$€£¥#/:.,+-])(?:G-)?(\\d{3}[- ]\\d{3}|\\d{4,8})(?![\\d%]|[-/:.,]\\d)")

    /// Codes with letters, right after the code word ("code: X7K2PQ"). Needs a digit and a capital letter.
    private static let mixed = try? NSRegularExpression(
        pattern: "\\b(?i:code|passcode)\\b(?:\\s+(?i:is))?[^A-Za-z0-9]{1,12}((?=[A-Z0-9]*\\d)(?=[A-Z0-9]*[A-Z])[A-Z0-9]{5,8})\\b",
        options: [])

    static func mentionsCode(_ text: String) -> Bool {
        codeWord?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// The code in a message, or nil.
    static func find(in text: String) -> String? {
        guard let codeWord, let number else { return nil }
        let ns = text as NSString
        let all = NSRange(location: 0, length: ns.length)
        let words = codeWord.matches(in: text, range: all).map(\.range)
        guard !words.isEmpty else { return nil }
        if let m = mixed?.firstMatch(in: text, range: all) { return ns.substring(with: m.range(at: 1)) }

        var best: (code: String, distance: Int)?
        for m in number.matches(in: text, range: all) {
            let r = m.range(at: 1)
            let digits = ns.substring(with: r).filter(\.isNumber)
            // A 4-digit year (1990–2039) is only a code when it comes straight after the code word.
            let yearLike = digits.count == 4 && (Int(digits).map { (1990...2039).contains($0) } ?? false)
            for w in words {
                // After the code word counts most ("Your code is 1234"); just before it counts too ("1234 is your code").
                let after = r.location - (w.location + w.length)
                let before = w.location - (r.location + r.length)
                let distance: Int
                if after >= 0 && after <= 80 { distance = after }
                else if before >= 0 && before <= 40 { distance = before + 40 }
                else { continue }
                if yearLike && distance > 12 { continue }
                if best == nil || distance < best!.distance { best = (digits, distance) }
            }
        }
        return best?.code
    }
}

/// Settings → Capture → Keep it ready.
struct SignInCodeSettings: View {
    @AppStorage(SignInCodes.enabledKey) private var enabled = true
    @AppStorage(SignInCodes.fastKey) private var fast = true

    var body: some View {
        Toggle("Copy sign-in codes from new emails", isOn: $enabled)
        Text("When a website emails you a verification code, Pilot Mail copies it and tells you, so you can press ⌘V in your browser. It's wiped from the clipboard after 2 minutes if you haven't copied anything else.")
            .font(.caption).foregroundStyle(.secondary)
        Toggle("Check Gmail every 30 seconds", isOn: $fast)
        Text("Instead of every 2 minutes, so codes and new mail arrive quickly. iCloud already tells Pilot Mail the moment mail arrives.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
