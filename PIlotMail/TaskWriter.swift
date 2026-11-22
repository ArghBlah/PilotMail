import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Writes a short to-do from an email, using Apple's on-device model when available.
/// Nothing leaves your Mac. Falls back to a simple rule if Apple Intelligence is off or unsupported.
enum TaskWriter {
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// - Parameters:
    ///   - text: the email's plain text, or just the part you highlighted
    ///   - highlighted: true if `text` is a highlighted selection
    static func suggest(text: String, subject: String, sender: String, highlighted: Bool) async -> String {
        let fallback = simpleSuggestion(text: text, subject: subject, sender: sender, highlighted: highlighted)
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable {
            do {
                let session = LanguageModelSession(instructions: """
                    You turn emails into to-do items for the person who received them.
                    Reply with ONE to-do only: an imperative phrase of 3 to 12 words, like \
                    "Create report for campaign performance" or "Send Maria the signed contract".
                    No quotes, no bullet, no trailing period, no explanation.
                    If the email asks for several things, pick the most recent or most important request.
                    """)
                let prompt = """
                    From: \(sender)
                    Subject: \(subject)
                    \(highlighted ? "The recipient highlighted this part:" : "Email:")
                    \(String(text.prefix(5000)))
                    """
                let response = try await session.respond(to: prompt)
                let line = clean(response.content)
                if !line.isEmpty { return line }
            } catch {
                // The model declined or failed; use the simple version.
            }
        }
        #endif
        return fallback
    }

    private static func simpleSuggestion(text: String, subject: String, sender: String, highlighted: Bool) -> String {
        if highlighted {
            let firstSentence = text.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? text
            return String(firstSentence.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        }
        let s = subject.replacingOccurrences(of: "^(re|fwd?|fw):\\s*", with: "", options: [.regularExpression, .caseInsensitive])
        return "Follow up with \(sender.split(separator: " ").first.map(String.init) ?? sender): \(s)"
    }

    private static func clean(_ s: String) -> String {
        var line = s.split(separator: "\n").first.map(String.init) ?? s
        line = line.trimmingCharacters(in: CharacterSet(charactersIn: " \t\"'•-*."))
        return String(line.prefix(140))
    }
}
