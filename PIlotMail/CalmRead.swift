import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Calm view for the emails you dread
//
// Some emails are hard to open: a landlord, a bill, a tense work thread. Calm view reads it for you first and
// shows the gist in plain, neutral words, what they're actually asking, any deadline, and one tiny first step.
// The original is always one click away. Mark a conversation (or everyone from a sender) as a "hard one",
// and it always opens calmly, with the original tucked away until you choose to look.

struct CalmReading: Equatable {
    var gist: String
    var asks: [String]
    var deadline: String?
    var firstStep: String
    var byAI: Bool
}

@MainActor @Observable
final class CalmRead {
    static let shared = CalmRead()
    private let d = UserDefaults.standard

    var hardThreads: [String] { didSet { d.set(hardThreads, forKey: "hardThreads") } }
    var hardSenders: [String] { didSet { d.set(hardSenders, forKey: "hardSenders") } }
    /// Readings already made, by conversation and message count, so reopening is instant.
    @ObservationIgnored private var cache: [String: CalmReading] = [:]

    private init() {
        hardThreads = UserDefaults.standard.stringArray(forKey: "hardThreads") ?? []
        hardSenders = UserDefaults.standard.stringArray(forKey: "hardSenders") ?? []
    }

    func isHard(_ c: Conversation) -> Bool {
        hardThreads.contains(c.id) || c.threads.contains { !$0.fromAddress.isEmpty && hardSenders.contains($0.fromAddress) }
    }

    func toggleHard(_ c: Conversation) {
        if let i = hardThreads.firstIndex(of: c.id) { hardThreads.remove(at: i) } else { hardThreads.append(c.id) }
    }

    func toggleHardSender(_ address: String) {
        guard !address.isEmpty else { return }
        if let i = hardSenders.firstIndex(of: address) { hardSenders.remove(at: i) } else { hardSenders.append(address) }
    }

    /// Words that often come with a heavy email. Only used to offer calm view, never to hide anything.
    static let heavyWords = ["urgent", "overdue", "past due", "final notice", "disappointed", "unacceptable", "complaint",
                             "legal action", "lawyer", "attorney", "collections", "eviction", "termination", "violation",
                             "penalty", "late fee", "frustrated", "escalat",
                             "final warning", "outstanding balance", "irs", "audit", "summons", "breach of"]

    static func seemsHeavy(_ c: Conversation, _ messages: [MailMessage]) -> Bool {
        let text = (c.title + " " + (messages.last.map { String(MIME.plainText($0.html).prefix(3000)) } ?? "")).lowercased()
        // Whole words only, so "irs" doesn't match "first".
        return heavyWords.contains { w in
            text.range(of: "\\b" + NSRegularExpression.escapedPattern(for: w), options: .regularExpression) != nil
        }
    }

    func reading(for c: Conversation, messages: [MailMessage]) async -> CalmReading {
        let key = "\(c.id)#\(messages.count)"
        if let r = cache[key] { return r }
        // The newest message from someone else is what needs dealing with.
        let m = messages.last { MIME.address($0.from).lowercased() != $0.account.lowercased() } ?? messages.last
        let text = m.map { EmailNotes.withoutQuotedReplies(MIME.plainText($0.html)) } ?? ""
        let sender = m?.fromName ?? c.from
        var r = await TaskWriter.calmRead(text: text, subject: c.title, sender: sender)
            ?? Self.simpleReading(text: text, sender: sender)
        if r.deadline == nil { r.deadline = Self.firstDate(in: text) }
        if cache.count > 300 { cache.removeAll() }    // keeps memory use small over a long day
        cache[key] = r
        return r
    }

    /// Without Apple Intelligence: the first couple of sentences, the questions and requests, and any date.
    static func simpleReading(text: String, sender: String) -> CalmReading {
        let sentences = text.replacingOccurrences(of: "\n", with: " ")
            .components(separatedBy: CharacterSet(charactersIn: ".!?"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { $0.filter(\.isLetter).count > 12 }
        let askWords = ["please", "could you", "can you", "would you", "need you", "let me know", "send", "confirm", "pay", "reply"]
        let asks = text.components(separatedBy: CharacterSet(charactersIn: ".!\n"))
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { s in s.hasSuffix("?") || askWords.contains { s.lowercased().contains($0) } }
            .filter { $0.count > 10 && $0.count < 200 }
        let gist = sentences.prefix(2).joined(separator: ". ")
        return CalmReading(gist: gist.isEmpty ? "A message from \(sender)." : gist + ".",
                           asks: Array(asks.prefix(4)),
                           deadline: nil,
                           firstStep: "Read it once, slowly, then write down the one thing they need from you",
                           byAI: false)
    }

    static func firstDate(in text: String) -> String? {
        guard let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else { return nil }
        let ns = text as NSString
        let match = det.matches(in: text, range: NSRange(location: 0, length: min(ns.length, 4000)))
            .first { ($0.date ?? .distantPast) > Date().addingTimeInterval(-86400) }
        guard let date = match?.date else { return nil }
        return date.formatted(date: .complete, time: .omitted)
    }
}

extension TaskWriter {
    /// Calm view: the email in plain, neutral words. Returns nil when Apple Intelligence isn't available.
    static func calmRead(text: String, subject: String, sender: String) async -> CalmReading? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable, !text.isEmpty {
            do {
                let session = LanguageModelSession(instructions: """
                    You help a person with ADHD who feels anxious about an email. Read it for them and restate it calmly.
                    Use neutral, kind, plain words. Leave out blame, pressure, sarcasm, capital letters and urgency words.
                    Keep every real fact: who, what, amounts, dates. Never invent anything.
                    Reply in exactly this format, plain text, no markdown:
                    Gist: one or two calm sentences about what the email is about.
                    Asks:
                    - one short line per thing they are asking the reader to do (0 to 4 lines)
                    Deadline: the date or time they need it by, or "none"
                    First step: one tiny, concrete action of under 5 minutes to get started, as an imperative phrase
                    """)
                let prompt = """
                    From: \(sender)
                    Subject: \(subject)
                    Email:
                    \(String(text.prefix(6000)))
                    """
                let response = try await session.respond(to: prompt)
                var gist = "", asks: [String] = [], deadline: String?, step = ""
                var inAsks = false
                for raw in response.content.replacingOccurrences(of: "**", with: "").components(separatedBy: .newlines) {
                    let line = raw.trimmingCharacters(in: .whitespaces)
                    let lower = line.lowercased()
                    if lower.hasPrefix("gist:") { gist = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces); inAsks = false }
                    else if lower.hasPrefix("asks:") { inAsks = true }
                    else if lower.hasPrefix("deadline:") {
                        let v = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
                        deadline = v.lowercased().hasPrefix("none") || v.isEmpty ? nil : v
                        inAsks = false
                    } else if lower.hasPrefix("first step:") {
                        step = String(line.dropFirst(11)).trimmingCharacters(in: .whitespaces); inAsks = false
                    } else if inAsks, line.hasPrefix("-") || line.hasPrefix("•") || line.hasPrefix("*") {
                        let a = line.dropFirst().trimmingCharacters(in: .whitespaces)
                        if a.filter(\.isLetter).count >= 3 { asks.append(a) }
                    }
                }
                if !gist.isEmpty {
                    return CalmReading(gist: gist, asks: Array(asks.prefix(4)), deadline: deadline,
                                       firstStep: step.isEmpty ? "Write one sentence back saying you've seen it" : step,
                                       byAI: true)
                }
            } catch {
                // The model declined or failed; the simple version is used instead.
            }
        }
        #endif
        return nil
    }

    /// A short, warm first draft of a reply, with [brackets] for anything only you know.
    static func draftReply(text: String, subject: String, sender: String, asks: [String]) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable {
            do {
                let session = LanguageModelSession(instructions: """
                    Write a short first draft of a reply email for someone who finds this email stressful.
                    2 to 5 sentences. Warm, calm, plain and confident; no over-apologising.
                    Address what they asked. Where you don't know a fact (a date, an amount, a decision), write a placeholder in [square brackets].
                    Start with a greeting using the sender's first name. No subject line, and end before the sign-off name.
                    """)
                var prompt = "From: \(sender)\nSubject: \(subject)\n"
                if !asks.isEmpty { prompt += "They are asking:\n" + asks.map { "- \($0)" }.joined(separator: "\n") + "\n" }
                prompt += "Email:\n\(String(text.prefix(5000)))"
                let response = try await session.respond(to: prompt)
                let out = response.content.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !out.isEmpty { return out }
            } catch {}
        }
        #endif
        return nil
    }
}

// MARK: - The calm view itself

struct CalmReadView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    let conversation: Conversation
    let messages: [MailMessage]
    var showOriginal: () -> Void = {}

    @State private var reading: CalmReading?
    @State private var breathing = false
    @State private var drafting = false
    @State private var done: String?
    @State private var store = CalmRead.shared

    private var theirs: MailMessage? {
        messages.last { MIME.address($0.from).lowercased() != $0.account.lowercased() } ?? messages.last
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .firstTextBaseline) {
                Label("Calm view", systemImage: "leaf").font(.title2.bold()).foregroundStyle(.green)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("From \(theirs?.fromName ?? conversation.from) · \(conversation.title)")
                .font(.callout).foregroundStyle(.secondary).lineLimit(2)

            if let r = reading {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        section("The gist", icon: "text.bubble") { Text(r.gist).font(.title3) }
                        if !r.asks.isEmpty {
                            section("What they're asking", icon: "checklist") {
                                ForEach(r.asks, id: \.self) { a in
                                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                                        Image(systemName: "circle").font(.caption2).foregroundStyle(.secondary)
                                        Text(a)
                                    }
                                }
                            }
                        } else {
                            section("What they're asking", icon: "checklist") {
                                Text("Nothing specific. This may just be for your information.").foregroundStyle(.secondary)
                            }
                        }
                        if let dl = r.deadline {
                            section("By when", icon: "calendar") { Text(dl) }
                        }
                        section("One tiny first step", icon: "figure.walk") {
                            Text(r.firstStep).font(.headline)
                        }
                        if !r.byAI {
                            Text("Apple Intelligence isn't on, so this is a simple version: the first lines, the questions, and any date.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let done {
                    Label(done, systemImage: "checkmark.circle.fill").foregroundStyle(.green).font(.callout)
                }
                actions(r)
            } else {
                // While it reads: one slow breath.
                VStack(spacing: 14) {
                    Circle()
                        .fill(Color.green.opacity(0.18))
                        .overlay(Circle().strokeBorder(Color.green.opacity(0.5), lineWidth: 2))
                        .frame(width: breathing ? 120 : 60, height: breathing ? 120 : 60)
                        .animation(.easeInOut(duration: 4).repeatForever(autoreverses: true), value: breathing)
                    Text(breathing ? "Breathe in… and out…" : "Reading it for you…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { breathing = true }
            }
        }
        .padding(22)
        .frame(width: 520, height: 560)
        .task {
            reading = await store.reading(for: conversation, messages: messages)
        }
    }

    private func section<Content: View>(_ title: String, icon: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(title, systemImage: icon).font(.caption.bold()).foregroundStyle(.secondary).textCase(.uppercase)
            content()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.green.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
    }

    @ViewBuilder private func actions(_ r: CalmReading) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { primary(r); Spacer(); secondary }
            VStack(alignment: .leading, spacing: 8) { HStack { primary(r) }; HStack { secondary } }
        }
    }

    @ViewBuilder private func primary(_ r: CalmReading) -> some View {
        Button {
            drafting = true
            Task { await draftReply(r); drafting = false }
        } label: {
            if drafting { ProgressView().controlSize(.small) } else { Label("Draft a reply for me", systemImage: "sparkles") }
        }
        .buttonStyle(.borderedProminent).tint(.green)
        .disabled(theirs == nil || drafting)
        .help("Opens a short, kind draft you can edit. Nothing is sent until you press Send.")
        Button { giveItTenMinutes(r) } label: { Label("Give it 10 minutes", systemImage: "timer") }
            .help("Makes it a to-do and starts a 10-minute focus timer")
        Menu("More") {
            Button("Make It a To-do") { _ = makeTodo(r); done = "Added to your to-dos, with these notes." }
            Button("Not Now: Remind Me Tomorrow Morning") {
                let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: Date()))!
                let at = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: tomorrow) ?? tomorrow
                Task { await model.remind(conversation, at: at) }
                done = "It'll come back tomorrow at 9 AM. That's a fine choice."
            }
            Divider()
            Button(store.isHard(conversation) ? "Stop Opening This Calmly" : "Always Open This Calmly") { store.toggleHard(conversation) }
            if let a = conversation.threads.map(\.fromAddress).first(where: { !$0.isEmpty }) {
                Button(store.hardSenders.contains(a) ? "Stop Opening Mail from \(a) Calmly" : "Always Open Mail from \(a) Calmly") {
                    store.toggleHardSender(a)
                }
            }
        }
        .fixedSize()
    }

    private var secondary: some View {
        Button("Read the original") { showOriginal(); dismiss() }
            .buttonStyle(.link)
    }

    private func makeTodo(_ r: CalmReading) -> TodoItem {
        var notes = "— Calm view —\n\(r.gist)"
        if !r.asks.isEmpty { notes += "\nThey're asking:\n" + r.asks.map { "- \($0)" }.joined(separator: "\n") }
        if let dl = r.deadline { notes += "\nBy: \(dl)" }
        let t = model.addTodo(title: r.firstStep, notes: notes, conversation: conversation, message: theirs)
        if t.estimateMinutes == nil { t.estimateMinutes = 10 }
        if t.energy == nil { t.energy = .low }
        model.save()
        return t
    }

    private func giveItTenMinutes(_ r: CalmReading) {
        let t = makeTodo(r)
        PilotFocus.shared.startFocus(minutes: 10, todo: t)
        done = "10 minutes, starting now. You only have to start."
    }

    private func draftReply(_ r: CalmReading) async {
        guard let m = theirs else { return }
        var d = ComposeDraft.reply(to: m, all: false, me: m.account)
        let text = EmailNotes.withoutQuotedReplies(MIME.plainText(m.html))
        if let body = await TaskWriter.draftReply(text: text, subject: conversation.title, sender: m.fromName, asks: r.asks) {
            d.body = body + "\n" + d.body
        } else {
            let first = m.fromName.split(separator: " ").first.map(String.init) ?? ""
            d.body = "Hi \(first),\n\nThanks for your message. [Your answer]\n" + d.body
        }
        openWindow(value: d)
        done = "Your draft is open. Edit what you like; nothing goes out until you press Send."
    }
}

/// In a "hard one": the messages wait behind this card until you choose.
struct CalmGate: View {
    let openCalm: () -> Void
    let showOriginal: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "leaf.circle").font(.system(size: 40)).foregroundStyle(.green)
            Text("This is one of your hard ones").font(.title3.bold())
            Text("Calm view reads it for you first and shows the gist, what they're asking, and one tiny step.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            HStack {
                Button { openCalm() } label: { Label("Open in calm view", systemImage: "leaf") }
                    .buttonStyle(.borderedProminent).tint(.green)
                Button("Show the original", action: showOriginal)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity)
        .background(Color.green.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
    }
}
