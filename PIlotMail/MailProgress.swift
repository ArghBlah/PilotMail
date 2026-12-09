import SwiftUI
import AppKit

// MARK: - Checking mail: the panel at the bottom of the sidebar (5.5)
//
// While mail is being checked, a small panel under the sidebar shows each account, what its server answered,
// and how many conversations came in, then the emails being downloaded. When everything went well it goes
// away by itself. If something went wrong it stays, and Details shows the full message (you can select and
// copy it to share).
// Checks you start (Check Mail, ⌘R, opening the app) always show it. The automatic ones every couple of minutes
// only show it if there's a problem, unless you turn that on in Settings → Capture → Keep it ready.

@MainActor @Observable
final class MailCheckProgress {
    static let shared = MailCheckProgress()

    enum State: Equatable {
        case waiting, checking
        case done(new: Int, total: Int)
        case failed(String)
    }

    struct Row: Identifiable, Equatable {
        let id: String              // the account's address
        var state: State = .waiting
        var server = ""
        var started = Date()
        var finished: Date?
        var detail = ""             // the full story, for Details
    }

    private(set) var rows: [Row] = []
    private(set) var downloaded = 0
    private(set) var toDownload = 0
    var visible = false
    var expanded = false
    @ObservationIgnored private var hideTask: Task<Void, Never>?
    @ObservationIgnored private var quiet = false

    var showAutomatic: Bool { UserDefaults.standard.bool(forKey: "showAutoCheckProgress") }

    var problems: [Row] { rows.filter { if case .failed = $0.state { return true }; return false } }
    var busy: Bool { rows.contains { $0.state == .waiting || $0.state == .checking } || toDownload > downloaded }

    /// 0…1 across the accounts, then the downloads.
    var fraction: Double {
        guard !rows.isEmpty else { return 0 }
        let accounts = Double(rows.filter { $0.finished != nil }.count) / Double(rows.count)
        guard toDownload > 0 else { return accounts }
        return accounts * 0.6 + 0.4 * Double(downloaded) / Double(toDownload)
    }

    func begin(_ accounts: [Account], quiet: Bool) {
        hideTask?.cancel()
        self.quiet = quiet && !showAutomatic
        rows = accounts.map { a in
            Row(id: a.email, server: a.imap.map { "\($0.imapHost) (IMAP)" } ?? "Gmail (gmail.googleapis.com)")
        }
        downloaded = 0
        toDownload = 0
        if !self.quiet { visible = true }
    }

    func checking(_ email: String) { update(email) { $0.state = .checking; $0.started = Date() } }

    /// An account that went away while it was being checked.
    func skip(_ email: String) {
        rows.removeAll { $0.id == email }
        hideIfDone()
    }

    func done(_ email: String, new: Int, total: Int) {
        update(email) { r in
            r.state = .done(new: new, total: total)
            r.finished = Date()
            r.detail = "\(r.id): OK. \(total) conversation\(total == 1 ? "" : "s") in the inbox, \(new) new or updated. "
                + "Took \(String(format: "%.1f", Date().timeIntervalSince(r.started))) s."
        }
    }

    func failed(_ email: String, _ error: Error) {
        ProblemLog.shared.note("Checking mail", "\(email): \(Self.plainWords(error)) (\(String(describing: error)))")      // (8.1)
        update(email) { r in
            r.state = .failed(Self.plainWords(error))
            r.finished = Date()
            r.detail = """
            Account: \(r.id)
            Server: \(r.server)
            When: \(Date().formatted(date: .abbreviated, time: .standard))
            What happened: \(error.localizedDescription)
            Technical details: \(String(describing: error))
            """
        }
        hideTask?.cancel()
        visible = true            // problems always show, even for automatic checks
    }

    /// The inboxes are all in. Downloads may still be going.
    func finishAccounts() { hideIfDone() }

    func downloading(done: Int, of total: Int) {
        downloaded = done
        toDownload = total
        if done >= total { hideIfDone() }
    }

    func dismiss() {
        hideTask?.cancel()
        visible = false
        expanded = false
    }

    var detailsText: String {
        let probs = problems
        let list = probs.isEmpty ? rows : probs
        return "Pilot Mail mail check, \(Date().formatted(date: .abbreviated, time: .shortened))\n\n"
            + list.map(\.detail).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    private func hideIfDone() {
        guard !busy, problems.isEmpty, visible else { return }
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, !self.busy, self.problems.isEmpty else { return }
            withPilotAnimation { self.visible = false }
        }
    }

    private func update(_ email: String, _ change: (inout Row) -> Void) {
        guard let i = rows.firstIndex(where: { $0.id == email }) else { return }
        change(&rows[i])
    }

    /// A short, plain reason for the row (the full text is in Details).
    private static func plainWords(_ error: Error) -> String {
        if case APIError.notSignedIn = error { return "Needs signing in again" }
        if case APIError.http(let code, _) = error {
            switch code {
            case 401: return "Sign-in expired (401)"
            case 403: return "Not allowed (403)"
            case 429: return "Too many requests, try later (429)"
            case 500...599: return "Server trouble (\(code))"
            default: return "Error \(code)"
            }
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet: return "No internet connection"
            case NSURLErrorTimedOut: return "Timed out"
            case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return "Server not found"
            default: return "Network problem"
            }
        }
        let s = error.localizedDescription
        return s.count > 40 ? String(s.prefix(39)) + "…" : s
    }
}

struct MailCheckPanel: View {
    @Environment(AppModel.self) private var model
    @State private var progress = MailCheckProgress.shared
    @State private var copied = false

    var body: some View {
        if progress.visible && !progress.rows.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(title).font(.caption.bold())
                    Spacer(minLength: 0)
                    if !progress.problems.isEmpty {
                        Button(progress.expanded ? "Hide Details" : "Details") {
                            withPilotAnimation { progress.expanded.toggle() }
                        }
                        .buttonStyle(.link).font(.caption)
                    }
                    if !progress.busy {
                        Button { progress.dismiss() } label: { Image(systemName: "xmark").font(.caption2.bold()) }
                            .buttonStyle(.borderless)
                            .pilotTip("Close")
                    }
                }
                ProgressView(value: progress.fraction).controlSize(.small)
                ForEach(progress.rows) { r in
                    HStack(spacing: 5) {
                        icon(r.state)
                        Text(r.id).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 4)
                        Text(status(r.state)).foregroundStyle(color(r.state)).lineLimit(1)
                    }
                    .font(.caption2)
                    .help(r.detail.isEmpty ? r.server : r.detail)
                }
                if progress.toDownload > 0 {
                    Text(progress.downloaded < progress.toDownload
                         ? "Downloading emails: \(progress.downloaded) of \(progress.toDownload)"
                         : "Downloaded \(progress.toDownload) email\(progress.toDownload == 1 ? "" : "s")")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                if progress.expanded {
                    ScrollView {
                        Text(progress.detailsText)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 160)
                    .padding(6)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                    HStack {
                        Button(copied ? "Copied" : "Copy Details") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(progress.detailsText, forType: .string)
                            copied = true
                            Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
                        }
                        Button("Try Again") { Task { await model.checkMail() } }
                    }
                    .controlSize(.small)
                }
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.quaternary))
            .padding(8)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var title: String {
        let p = progress.problems.count
        if progress.busy { return "Checking mail…" }
        if p > 0 { return p == 1 ? "1 account had a problem" : "\(p) accounts had a problem" }
        return "Mail is up to date"
    }

    @ViewBuilder private func icon(_ s: MailCheckProgress.State) -> some View {
        switch s {
        case .waiting: Image(systemName: "circle.dotted").foregroundStyle(.secondary)
        case .checking: ProgressView().controlSize(.mini)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    private func status(_ s: MailCheckProgress.State) -> String {
        switch s {
        case .waiting: return "Waiting"
        case .checking: return "Checking…"
        case .done(let new, let total): return new > 0 ? "\(new) new · \(total)" : "Up to date · \(total)"
        case .failed(let why): return why
        }
    }

    private func color(_ s: MailCheckProgress.State) -> Color {
        if case .failed = s { return .orange }
        return .secondary
    }
}

// MARK: - Staying in the menu bar when you close or quit (5.5)
//
// A Mac app can only check mail while it's running. With this on, closing the window or pressing ⌘Q tucks
// Pilot Mail into the menu bar instead: no window, no Dock icon, but it keeps checking mail, shows how much is
// unread up there, and sends its notifications. "Quit Pilot Mail Completely" in the menu bar really quits.
// To-do reminders don't need any of this: they're handed to macOS when you set them, so they arrive even
// when Pilot Mail is completely quit.

@MainActor @Observable
final class BackgroundMode {
    static let shared = BackgroundMode()
    static let key = "keepRunningInMenuBar"

    var enabled: Bool {
        get { access(keyPath: \.enabled); return UserDefaults.standard.bool(forKey: Self.key) }
        set { withMutation(keyPath: \.enabled) { UserDefaults.standard.set(newValue, forKey: Self.key) } }
    }
    /// True while it's tucked away in the menu bar.
    private(set) var tucked = false
    @ObservationIgnored var reallyQuit = false

    private init() {
        // Logging out, restarting or shutting down always quits for real.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { BackgroundMode.shared.reallyQuit = true }
        }
    }

    func tuckAway() {
        for w in NSApp.windows where w.isVisible && w.styleMask.contains(.titled) { w.performClose(nil) }
        NSApp.setActivationPolicy(.accessory)
        tucked = true
        if !UserDefaults.standard.bool(forKey: "toldAboutMenuBar") {
            UserDefaults.standard.set(true, forKey: "toldAboutMenuBar")
            Notifier.now(title: "Pilot Mail is still checking your mail",
                         body: "It's in the menu bar now. To quit completely, choose Quit Pilot Mail Completely from there.", level: .quiet, group: .mail)
        }
    }

    /// A Pilot Mail window opened again: back in the Dock.
    func cameBack() {
        guard tucked else { return }
        tucked = false
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    func quitCompletely() {
        reallyQuit = true
        NSApp.terminate(nil)
    }
}

final class PilotAppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let b = BackgroundMode.shared
            guard b.enabled, !b.reallyQuit else {
                Outgoing.shared.stop()
                return .terminateNow
            }
            b.tuckAway()
            return .terminateCancel
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { _ = BackgroundMode.shared }     // starts listening for log out / shut down
    }
}

/// Settings → Capture → Keep it ready.
struct BackgroundSettings: View {
    @State private var mode = BackgroundMode.shared
    @AppStorage("menuBarUnread") private var showUnread = true
    @AppStorage("showAutoCheckProgress") private var showAutoProgress = false

    var body: some View {
        @Bindable var mode = mode
        Toggle("Keep checking mail in the menu bar when I close or quit Pilot Mail", isOn: $mode.enabled)
        Text("Closing the window or pressing ⌘Q tucks Pilot Mail into the menu bar: it keeps checking mail and sending notifications, without a window or Dock icon. To quit completely, use Quit Pilot Mail Completely in the menu bar. (A Mac app can't check mail while it's fully quit; macOS doesn't allow it.)")
            .font(.caption).foregroundStyle(.secondary)
        Toggle("Show how many emails are unread in the menu bar", isOn: $showUnread)
        Toggle("Show the mail-check panel for automatic checks too", isOn: $showAutoProgress)
        Text("Pilot Mail checks for mail every couple of minutes. The panel at the bottom of the sidebar always shows when you check yourself, and when something goes wrong. Turn this on to see it every time.")
            .font(.caption).foregroundStyle(.secondary)
        Text("To-do reminders arrive even when Pilot Mail is completely quit: they're handed to macOS when you set them.")
            .font(.caption).foregroundStyle(.secondary)
    }
}

extension BackgroundMode {
    /// While tucked away in the menu bar (no window to look at), a notification for new mail.
    /// Mail held back for your next delivery waits for it, as usual.
    func newMail(_ model: AppModel, before: Set<String>) {
        guard tucked else { return }
        let held = CalmMail.shared.held
        let fresh = model.inboxThreads.filter {
            $0.unread && !$0.lastFromMe && !held.contains($0.id) && !before.contains("\($0.id)#\($0.messageCount)") && !Screener.shared.isWaiting($0, model)   // (7.5) new senders stay quiet
                && QuietTimes.shared.allowsAlert(account: $0.account, important: CalmMail.shared.isVIP($0, model))   // (7.3)
        }
        .sorted { $0.date > $1.date }
        guard let first = fresh.first else { return }
        let body = fresh.count == 1 ? "\(first.from): \(first.subject)"
                                    : "\(first.from): \(first.subject), and \(fresh.count - 1) more"
        Notifier.now(title: fresh.count == 1 ? "New mail" : "\(fresh.count) new emails", body: body, level: .normal, group: .mail)
    }
}
