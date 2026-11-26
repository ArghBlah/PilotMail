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

    /// A short summary of an email plus the things worth keeping (asks, deadlines, names, numbers).
    /// Returns nil when Apple Intelligence isn't available.
    static func summarize(text: String, subject: String, sender: String, task: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable {
            do {
                let session = LanguageModelSession(instructions: """
                    You write notes for a to-do that came from an email, so the person never has to reread the email.
                    Reply in exactly this format, plain text, no markdown, no bold:
                    Summary: one or two sentences saying what the email is about and why it matters.
                    What they need from you: one sentence naming the action and who is asking.
                    By when: the deadline exactly as written in the email. Leave this line out if there is none.
                    Key points:
                    - one short line per important fact: requests, decisions, names, amounts, places, things to bring or attach
                    Use 2 to 6 key points. Copy exact dates, times, numbers and names from the email. Do not invent anything.
                    """)
                let prompt = """
                    To-do: \(task)
                    From: \(sender)
                    Subject: \(subject)
                    Email:
                    \(String(text.prefix(6000)))
                    """
                let response = try await session.respond(to: prompt)
                let out = response.content
                    .replacingOccurrences(of: "**", with: "")
                    .split(separator: "\n", omittingEmptySubsequences: true)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { $0.contains(where: \.isLetter) || $0.contains(where: \.isNumber) }
                    .map { $0.hasPrefix("* ") || $0.hasPrefix("• ") ? "- " + $0.dropFirst(2) : $0 }
                    .joined(separator: "\n")
                if !out.isEmpty { return out }
            } catch {
                // The model declined or failed.
            }
        }
        #endif
        return nil
    }

    /// Sorts repeating calendar events: personal routines (habit or time block) versus everything else.
    /// Returns one answer per item, in order, or nil when Apple Intelligence isn't available.
    static func classifyRoutines(_ items: [(title: String, minutes: Int)]) async -> [Routine.Kind?]? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable, !items.isEmpty {
            do {
                let session = LanguageModelSession(instructions: """
                    You sort someone's REPEATING calendar events. For each numbered event, answer on its own line:
                    "<number>: HABIT" for a personal chore, habit or errand they do themselves (take meds, shave, move the car for street sweeping, laundry, gym, journaling).
                    "<number>: BLOCK" for a time block that shapes their day (work hours, commute, school, deep work, sleep).
                    "<number>: EVENT" for anything else: meetings, appointments, classes with others, calls, birthdays, holidays, reminders about other people.
                    When unsure, answer EVENT. One line per event, nothing else.
                    """)
                let list = items.enumerated().map { i, it in
                    "\(i + 1). \(it.title)" + (it.minutes > 0 ? " (\(it.minutes) min)" : " (all day)")
                }.joined(separator: "\n")
                let response = try await session.respond(to: list)
                var out = [Routine.Kind?](repeating: nil, count: items.count)
                for line in response.content.components(separatedBy: .newlines) {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    guard parts.count == 2,
                          let n = Int(parts[0].filter(\.isNumber)), n >= 1, n <= items.count else { continue }
                    let answer = parts[1].uppercased()
                    out[n - 1] = answer.contains("HABIT") ? .habit : answer.contains("BLOCK") ? .block : nil
                }
                return out
            } catch {
                // The model declined or failed; fall back to the word list.
            }
        }
        #endif
        return nil
    }

    /// Splits a to-do into small, concrete steps. Returns nil when Apple Intelligence isn't available.
    static func breakDown(title: String, notes: String, context: String) async -> [String]? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable {
            do {
                let session = LanguageModelSession(instructions: """
                    You help a person with ADHD get started on a task by breaking it into small steps.
                    Reply with 3 to 7 steps, one per line, in the order they should be done.
                    Each step is a short imperative phrase (3 to 12 words) that takes under 15 minutes.
                    Make the FIRST step tiny and easy, something that takes 2 minutes, like "Open the draft document".
                    Be concrete and specific to the task. No numbering, no bullets, no explanation, no headings.
                    """)
                var prompt = "Task: \(title)"
                if !notes.isEmpty { prompt += "\nNotes: \(String(notes.prefix(1500)))" }
                if !context.isEmpty { prompt += "\nFrom this email:\n\(String(context.prefix(3000)))" }
                let response = try await session.respond(to: prompt)
                // Keep only real steps: strip numbering, bullets and markdown, drop blank or junk lines.
                let steps = response.content
                    .replacingOccurrences(of: "**", with: "")
                    .components(separatedBy: .newlines)
                    .map { line in
                        line.replacingOccurrences(of: "^\\s*([-•*–]|\\d+[.):]|step \\d+[.:)]?)\\s*", with: "",
                                                  options: [.regularExpression, .caseInsensitive])
                            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'.")))
                    }
                    .filter { line in line.filter(\.isLetter).count >= 3 && line.count < 160 && !line.hasSuffix(":") }
                if !steps.isEmpty { return Array(steps.prefix(8)) }
            } catch {
                // The model declined or failed.
            }
        }
        #endif
        return nil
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
