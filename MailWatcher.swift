import Foundation
import AppKit

// MARK: - Instant new mail for iCloud (6.0)
//
// Gmail mail shows up at the next check (every couple of minutes). iCloud can do better: IMAP has "IDLE",
// where the app keeps a second connection open and the server says the moment something lands in the inbox.
// Each iCloud account gets a watcher: its own connection on its own thread, so it never holds up reading or
// sending. When the server says the inbox changed, Pilot Mail checks mail straight away (quietly).
//
// - It re-asks every 9 minutes (servers and home routers drop connections that stay silent too long).
// - A dropped connection is reopened after 5 seconds, then 10, 20… up to 5 minutes while the network is down.
// - After the Mac wakes from sleep it starts a fresh connection at once.
// - A refused password stops the watcher (so it can't lock your account by trying over and over).
// - It runs while Pilot Mail is open, or tucked away in the menu bar.

final class IMAPWatcher: @unchecked Sendable {
    @MainActor private static var all: [String: IMAPWatcher] = [:]
    @MainActor private static var wakeObserver: NSObjectProtocol?

    /// Starts watching an account's inbox (replacing any watcher it had).
    @MainActor static func start(email: String, settings: IMAPSettings, onChange: @escaping @Sendable () -> Void) {
        all[email]?.stop()
        let w = IMAPWatcher(email: email, settings: settings, onChange: onChange)
        all[email] = w
        w.begin()
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { for w in IMAPWatcher.all.values { w.kick() } }
            }
        }
    }

    @MainActor static func stop(_ email: String) {
        all[email]?.stop()
        all[email] = nil
    }

    private let email: String
    private let settings: IMAPSettings
    private let onChange: @Sendable () -> Void
    private let lock = NSLock()
    private var _stopped = false
    private var _kicked = false

    private init(email: String, settings: IMAPSettings, onChange: @escaping @Sendable () -> Void) {
        self.email = email
        self.settings = settings
        self.onChange = onChange
    }

    private var stopped: Bool { lock.withLock { _stopped } }
    private var kicked: Bool { lock.withLock { _kicked } }
    private func stop() { lock.withLock { _stopped = true } }
    private func kick() { lock.withLock { _kicked = true } }
    private func takeKick() -> Bool { lock.withLock { let k = _kicked; _kicked = false; return k } }

    private func begin() {
        let t = Thread { [self] in loop() }
        t.name = "PilotMail.watch.\(email)"
        t.qualityOfService = .utility
        t.start()
    }

    private func loop() {
        var session: IMAPSession?
        var wait: TimeInterval = 5
        while !stopped {
            do {
                if session == nil {
                    let s = try IMAPSession(settings: settings, email: email,
                                            password: Keychain.load(IMAPSettings.keychainKey(email)) ?? "")
                    guard s.canIdle else { s.close(); return }      // this server can't: the regular checks carry on
                    try s.select("INBOX")
                    session = s
                    _ = takeKick()
                }
                let changed = try session!.idle(for: 9 * 60, stop: { self.stopped || self.kicked })
                if changed && !stopped { onChange() }
                if takeKick() {                                   // woke from sleep: start afresh
                    session?.close()
                    session = nil
                }
                wait = 5
            } catch {
                session?.close()
                session = nil
                if case MailError.auth = error { return }
                // Wait a little (in short steps, so stopping or waking isn't held up), then try again.
                let until = Date().addingTimeInterval(wait)
                while Date() < until && !stopped && !kicked { Thread.sleep(forTimeInterval: 1) }
                wait = takeKick() ? 5 : min(wait * 2, 300)
            }
        }
        session?.close()
    }
}
