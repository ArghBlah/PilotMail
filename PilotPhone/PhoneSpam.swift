import SwiftUI

// MARK: - iOS Bayesian Spam Filter (backed by SpamFilterCore)
//
// Learns from your Spam folders, messages you report as spam, and real mail you handle (archive, complete,
// set aside, mark "Not Spam"). Never moves mail automatically: flags suspicious conversations with a badge
// and an inline banner so you decide with one tap.

@MainActor @Observable
final class PhoneSpamFilter {
    static let shared = PhoneSpamFilter()

    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: "phoneSpamFilterOn")
            if !enabled { flagged = [] }
        }
    }
    private(set) var flagged: Set<String> = []
    private(set) var spamCount = 0
    private(set) var hamCount = 0
    var learning = false

    static let minimum = BayesianSpamEngine.minimum
    static let cutoff = BayesianSpamEngine.cutoff
    var ready: Bool { spamCount >= Self.minimum && hamCount >= Self.minimum }

    @ObservationIgnored private let engine = BayesianSpamEngine(filename: "phone-spamfilter.json")
    @ObservationIgnored private var lastSpamCheck = Date.distantPast

    private init() {
        enabled = UserDefaults.standard.object(forKey: "phoneSpamFilterOn") as? Bool ?? true
        spamCount = engine.spamCount
        hamCount = engine.hamCount
    }

    private func trusted(_ t: MailThread, sentTo: Set<String>) -> Bool {
        let a = t.fromAddress.lowercased()
        let calm = PhoneCalm.shared
        return t.lastFromMe
            || calm.isAllowed(a)
            || calm.isVIPSender(a)
            || calm.wroteTo.contains(a)
            || sentTo.contains(a)
            || engine.learnedStatus(for: t.id) == false
    }

    func review(_ threads: [MailThread], sentTo: Set<String>) {
        guard enabled, ready else { if !flagged.isEmpty { flagged = [] }; return }
        var next = flagged
        for t in threads {
            if !trusted(t, sentTo: sentTo) && engine.score(t) >= Self.cutoff {
                next.insert(t.id)
            } else {
                next.remove(t.id)
            }
        }
        if next != flagged { flagged = next }
    }

    func isSuspect(_ t: MailThread) -> Bool {
        enabled && flagged.contains(t.id)
    }

    func learn(_ threads: [MailThread], spam: Bool) {
        let changed = engine.learn(threads, spam: spam)
        guard !changed.isEmpty else { return }
        if !spam { for id in changed { flagged.remove(id) } }
        spamCount = engine.spamCount
        hamCount = engine.hamCount
    }

    func learnHandled(_ thread: MailThread) {
        guard engine.learnedStatus(for: thread.id) == nil && !flagged.contains(thread.id) else { return }
        learn([thread], spam: false)
    }

    func notSpam(_ thread: MailThread) {
        learn([thread], spam: false)
    }

    func forgetEverything() {
        engine.forgetEverything()
        flagged = []
        spamCount = 0
        hamCount = 0
        UserDefaults.standard.set(false, forKey: "phoneSpamFilterSeeded")
    }

    /// Seeds once from Spam + Inbox/Sent, then checks up to 40 newest Spam messages every 30 minutes.
    func keepLearning(_ model: PhoneModel) async {
        guard enabled, !learning else { return }
        let seeded = UserDefaults.standard.bool(forKey: "phoneSpamFilterSeeded")
        guard !seeded || Date().timeIntervalSince(lastSpamCheck) > 1_800 else { return }
        lastSpamCheck = Date()
        learning = true
        defer { learning = false }

        let calm = PhoneCalm.shared
        for a in model.accounts {
            guard let svc = model.mail(a.email),
                  let spam = try? await svc.threads(labelID: "SPAM", query: nil, max: seeded ? 40 : 120) else { continue }
            learn(spam.filter { engine.learnedStatus(for: $0.id) == nil && !calm.isAllowed($0.fromAddress) }, spam: true)
        }
        if !seeded {
            let real = (model.inbox + model.sentThreads).filter {
                !calm.isBlocked($0.fromAddress) && engine.learnedStatus(for: $0.id) == nil
            }
            learn(real, spam: false)
            UserDefaults.standard.set(true, forKey: "phoneSpamFilterSeeded")
        }
        review(model.inbox, sentTo: model.sentToAddresses)
    }
}

// MARK: - iOS Spam UI

struct PhoneSpamChip: View {
    let thread: MailThread
    @State private var filter = PhoneSpamFilter.shared

    var body: some View {
        if filter.isSuspect(thread) {
            Label("Probably spam", systemImage: "exclamationmark.octagon")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.brown)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.brown.opacity(0.14), in: Capsule())
        }
    }
}

struct PhoneSpamBanner: View {
    @Environment(PhoneModel.self) private var model
    let thread: MailThread
    let onReportSpam: () -> Void
    @State private var filter = PhoneSpamFilter.shared

    var body: some View {
        if filter.isSuspect(thread) {
            VStack(alignment: .leading, spacing: 8) {
                Label("This looks like spam", systemImage: "exclamationmark.octagon.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.brown)
                Text("Don't tap links or open attachments unless you're sure it's real.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 10) {
                    Button("It's Spam", role: .destructive) {
                        model.spam(thread)
                        onReportSpam()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    Button("It's Fine") {
                        filter.notSpam(thread)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.brown.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal)
        }
    }
}

struct PhoneSpamSettingsSection: View {
    @Environment(PhoneModel.self) private var model
    @Bindable private var filter = PhoneSpamFilter.shared
    @State private var confirmForget = false

    var body: some View {
        Section {
            Toggle("Mark mail that looks like spam", isOn: $filter.enabled)
            if filter.enabled {
                HStack(spacing: 8) {
                    if filter.learning {
                        ProgressView()
                        Text("Learning from your Spam folders…")
                    } else if filter.ready {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                        Text("Learned from \(filter.spamCount) spam and \(filter.hamCount) real emails.")
                    } else {
                        Image(systemName: "hourglass").foregroundStyle(.orange)
                        Text("Still learning: \(filter.spamCount) spam and \(filter.hamCount) real emails so far (needs \(PhoneSpamFilter.minimum) of each).")
                    }
                }
                .font(.footnote)
                Button("Forget Everything It Learned…", role: .destructive) { confirmForget = true }
            }
        } header: {
            Text("Learning spam filter")
        } footer: {
            Text("Learns on this iPhone from your Spam folders and what you report. It never moves mail automatically — suspicious emails get a badge so you can decide.")
        }
        .confirmationDialog("Forget everything the spam filter learned?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Forget and Start Over", role: .destructive) {
                filter.forgetEverything()
                Task { await filter.keepLearning(model) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It will learn again from your Spam folders and Inbox.")
        }
    }
}
