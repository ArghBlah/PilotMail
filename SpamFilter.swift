import SwiftUI
import AppKit

// MARK: - A spam filter that learns from you (macOS UI & wrapper over SpamFilterCore)
//
// Core Bayesian scoring, tokenization, and disk persistence live in SpamFilterCore.swift
// so both macOS and iOS share the exact same classifier.

@MainActor @Observable
final class SpamFilter {
    static let shared = SpamFilter()

    var enabled: Bool { didSet { UserDefaults.standard.set(enabled, forKey: "spamFilterOn"); if !enabled { flagged = [] } } }
    /// Conversations (thread ids) that look like spam right now.
    private(set) var flagged: Set<String> = []
    private(set) var spamCount = 0
    private(set) var hamCount = 0
    var learning = false

    static let minimum = BayesianSpamEngine.minimum
    static let cutoff = BayesianSpamEngine.cutoff

    var ready: Bool { spamCount >= Self.minimum && hamCount >= Self.minimum }

    @ObservationIgnored private let engine = BayesianSpamEngine()
    @ObservationIgnored private var lastSpamCheck = Date.distantPast

    private init() {
        enabled = UserDefaults.standard.object(forKey: "spamFilterOn") as? Bool ?? true
        spamCount = engine.spamCount
        hamCount = engine.hamCount
    }

    static func tokens(_ t: MailThread) -> Set<String> { BayesianSpamEngine.tokens(t) }
    func score(_ t: MailThread) -> Double { engine.score(t) }

    /// Mail that is never suspected.
    private func trusted(_ t: MailThread) -> Bool {
        let a = t.fromAddress
        return t.lastFromMe || SenderRules.shared.isAllowed(a) || CalmMail.shared.isVIPSender(a)
            || ContactBook.shared.hasWritten(to: a) || engine.learnedStatus(for: t.id) == false
    }

    /// Looks over a freshly loaded inbox and updates the "Probably spam" badges for it.
    func review(_ threads: [MailThread]) {
        guard enabled, ready else { if !flagged.isEmpty { flagged = [] }; return }
        var next = flagged
        for t in threads {
            if !trusted(t) && score(t) >= Self.cutoff { next.insert(t.id) } else { next.remove(t.id) }
        }
        if next != flagged { flagged = next }
    }

    func isSuspect(_ c: Conversation) -> Bool {
        enabled && c.threads.contains { flagged.contains($0.id) }
    }

    // MARK: Learning

    func learn(_ threads: [MailThread], spam: Bool) {
        let span = PilotPerf.begin("Spam learn"); defer { PilotPerf.end(span) }
        let changed = engine.learn(threads, spam: spam)
        guard !changed.isEmpty else { return }
        if !spam { for id in changed { flagged.remove(id) } }
        spamCount = engine.spamCount
        hamCount = engine.hamCount
    }

    func learnHandled(_ threads: [MailThread]) {
        let fresh = threads.filter { engine.learnedStatus(for: $0.id) == nil && !flagged.contains($0.id) }
        if !fresh.isEmpty { learn(fresh, spam: false) }
    }

    func notSpam(_ c: Conversation) { learn(c.threads, spam: false) }

    func forgetEverything() {
        engine.forgetEverything()
        flagged = []
        spamCount = 0
        hamCount = 0
        UserDefaults.standard.set(false, forKey: "spamFilterSeeded")
    }

    // MARK: Learning from your mailboxes

    func keepLearning(_ model: AppModel) async {
        guard enabled, !learning else { return }
        let seeded = UserDefaults.standard.bool(forKey: "spamFilterSeeded")
        guard !seeded || Date().timeIntervalSince(lastSpamCheck) > 1_800 else { return }
        lastSpamCheck = Date()
        learning = true
        let span = PilotPerf.begin("Spam keepLearning")
        defer { PilotPerf.end(span); learning = false }
        for a in model.accounts {
            guard let svc = model.mail(a.email),
                  let spam = try? await svc.threads(labelID: "SPAM", query: nil, max: seeded ? 40 : 200) else { continue }
            learn(spam.filter { engine.learnedStatus(for: $0.id) == nil && !SenderRules.shared.isAllowed($0.fromAddress) }, spam: true)
        }
        if !seeded {
            let real = (model.inboxThreads + model.sentThreads).filter {
                !SenderRules.shared.isBlocked($0.fromAddress) && engine.learnedStatus(for: $0.id) == nil
            }
            learn(real, spam: false)
            UserDefaults.standard.set(true, forKey: "spamFilterSeeded")
        }
        review(model.inboxThreads)
    }
}

// MARK: - Badge, banner and menu items

struct SpamChip: View {
    let conversation: Conversation
    @State private var filter = SpamFilter.shared

    var body: some View {
        if filter.isSuspect(conversation) {
            Chip(text: "Probably spam", color: .brown, icon: "exclamationmark.octagon")
                .help("Pilot Mail's spam filter thinks so. Right-click to say yes or no; it learns from your answer.")
        }
    }
}

struct SpamBanner: View {
    @Environment(AppModel.self) private var model
    let conversation: Conversation
    @State private var filter = SpamFilter.shared

    var body: some View {
        if filter.isSuspect(conversation) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.brown)
                Text("This looks like spam. Don't click links or open attachments unless you're sure it's real.")
                Spacer(minLength: 0)
                Button("It's Spam") { Task { await model.spam(conversation) } }.controlSize(.small)
                Button("It's Fine") { filter.notSpam(conversation) }.controlSize(.small)
            }
            .font(.callout)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(Color.brown.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct SpamMenuItems: View {
    let conversation: Conversation
    @State private var filter = SpamFilter.shared

    var body: some View {
        if filter.isSuspect(conversation) {
            Button("Not Spam (Teach the Filter)") { filter.notSpam(conversation) }
        }
    }
}

struct SpamFilterSection: View {
    @Environment(AppModel.self) private var model
    @State private var filter = SpamFilter.shared

    var body: some View {
        @Bindable var filter = filter
        Section("Learning spam filter") {
            Toggle("Mark mail that looks like spam", isOn: $filter.enabled)
            Text("Learns from your Spam folder and from what you report, right here on your Mac. It never moves or deletes anything itself: suspicious mail gets a “Probably spam” badge and you decide.")
                .font(.caption).foregroundStyle(.secondary)
            if filter.enabled {
                HStack {
                    if filter.learning {
                        ProgressView().controlSize(.small)
                        Text("Learning from your Spam folders…")
                    } else if filter.ready {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Learned from \(filter.spamCount) spam and \(filter.hamCount) real emails.")
                    } else {
                        Image(systemName: "hourglass").foregroundStyle(.orange)
                        Text("Still learning: \(filter.spamCount) spam and \(filter.hamCount) real emails so far. It starts marking mail at \(SpamFilter.minimum) of each.")
                    }
                    Spacer()
                }
                .font(.callout)
                HStack {
                    Button("Forget Everything It Learned…") { askToForget() }
                    Spacer()
                }
            }
        }
    }

    private func askToForget() {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let alert = NSAlert()
            alert.messageText = "Forget everything the spam filter learned?"
            alert.informativeText = "It will learn again from your Spam folders and inbox."
            alert.addButton(withTitle: "Forget and Start Over")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                filter.forgetEverything()
                await filter.keepLearning(model)
            }
        }
    }
}
