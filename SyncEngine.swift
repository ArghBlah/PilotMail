import SwiftUI
import SwiftData
import AppKit
import AuthenticationServices
import SystemConfiguration

// MARK: - The sync engine (7.6)
//
// Off until you choose Google Drive or Dropbox in Settings → Sync. Then it syncs every 2 minutes, about
// 20 seconds after you change something, and when you come back to Pilot Mail.
// - To-dos, tags, projects, conversation states and merges arrive straight away.
// - Settings arrive the next time Pilot Mail opens, because parts of the app read them once at the start.
//   (Settings → Sync has a Restart Now button when some are waiting.)
// - The first time a new Mac joins, what's already in the cloud wins for settings; its to-dos are added.

@MainActor @Observable
final class SyncEngine {
    static let shared = SyncEngine()
    @ObservationIgnored private let d = UserDefaults.standard

    var service: SyncService {
        didSet {
            d.set(service.rawValue, forKey: "syncService")
            connected = SyncAuth.shared.isConnected(service)
            accountName = nil; otherMacs = []; problem = nil
            if connected { syncSoon(1); Task { await refreshAccountName() } }
        }
    }
    var settingsToo: Bool { didSet { d.set(settingsToo, forKey: "syncSettingsOn") } }
    private(set) var connected: Bool
    private(set) var busy = false
    private(set) var lastSync: Date?
    private(set) var lastArrived = 0
    private(set) var problem: String? { didSet { ProblemLog.shared.note("Sync", problem) } }      // (8.1)
    private(set) var otherMacs: [OtherMac] = []
    private(set) var settingsWaiting = 0
    private(set) var accountName: String?

    struct OtherMac: Identifiable {
        let id: String
        let name: String
        let written: Date
        let file: CloudFile
    }

    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var soon: Task<Void, Never>?
    @ObservationIgnored private var again = false
    @ObservationIgnored private var quietUntil = Date.distantPast
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {
        let ud = UserDefaults.standard
        let s = SyncService(rawValue: ud.string(forKey: "syncService") ?? "") ?? .off
        service = s
        settingsToo = ud.object(forKey: "syncSettingsOn") as? Bool ?? true
        connected = SyncAuth.shared.isConnected(s)
        settingsWaiting = Self.waitingKeyCount(Self.loadWaiting())
    }

    // MARK: This Mac

    static var deviceID: String {
        if let id = UserDefaults.standard.string(forKey: "syncDeviceID") { return id }
        let id = UUID().uuidString.lowercased()
        UserDefaults.standard.set(id, forKey: "syncDeviceID")
        return id
    }
    static let deviceName: String = (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? "Mac"
    private var fileName: String { "mac-\(Self.deviceID).json" }

    // MARK: Files on this Mac

    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/Sync", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private static var ledgerURL: URL { folder.appendingPathComponent("ledger.json") }
    private static var waitingURL: URL { folder.appendingPathComponent("waiting-settings.json") }

    static func loadLedger() -> SyncLedger {
        (try? Data(contentsOf: ledgerURL)).flatMap { try? JSONDecoder().decode(SyncLedger.self, from: $0) } ?? SyncLedger()
    }
    static func saveLedger(_ l: SyncLedger) {
        if let data = try? JSONEncoder().encode(l) { try? data.write(to: ledgerURL, options: .atomic) }
    }
    static func loadWaiting() -> [String: SyncRecord] {
        (try? Data(contentsOf: waitingURL)).flatMap { try? JSONDecoder().decode([String: SyncRecord].self, from: $0) } ?? [:]
    }
    private static func saveWaiting(_ w: [String: SyncRecord]) {
        if w.isEmpty { try? FileManager.default.removeItem(at: waitingURL); return }
        if let data = try? JSONEncoder().encode(w) { try? data.write(to: waitingURL, options: .atomic) }
    }
    private static func waitingKeyCount(_ w: [String: SyncRecord]) -> Int {
        Set(w.keys.map { $0.components(separatedBy: SyncSettingsList.sep).first ?? $0 }).count
    }

    private func cacheFolder(_ s: SyncService) -> URL {
        let dir = Self.folder.appendingPathComponent("from-\(s.rawValue)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private func loadTags(_ s: SyncService) -> [String: String] {
        (try? Data(contentsOf: cacheFolder(s).appendingPathComponent("tags.json")))
            .flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }
    private func saveTags(_ t: [String: String], _ s: SyncService) {
        if let data = try? JSONEncoder().encode(t) { try? data.write(to: cacheFolder(s).appendingPathComponent("tags.json"), options: .atomic) }
    }

    /// Called first thing when Pilot Mail opens, before anything reads its settings:
    /// puts in place the settings that arrived from your other Macs last time.
    @discardableResult
    static func applyWaitingSettings() -> Bool {
        let waiting = loadWaiting()
        guard !waiting.isEmpty else { return false }
        saveWaiting([:])
        guard UserDefaults.standard.object(forKey: "syncSettingsOn") as? Bool ?? true else { return false }
        SyncSettingsList.apply(waiting)
        var ledger = loadLedger()
        for (id, r) in waiting { ledger.entries[SyncKind.setting.rawValue, default: [:]][id] = SyncLedgerEntry(h: r.h, s: r.s) }
        saveLedger(ledger)
        return true
    }

    // MARK: When to sync

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in
            Task { @MainActor in SyncEngine.shared.syncSoon(0) }
        }
        timer?.tolerance = 15      // (8.5) give, so macOS can group it with other wake-ups
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                let e = SyncEngine.shared
                if (e.lastSync ?? .distantPast) < Date().addingTimeInterval(-60) { e.syncSoon(1) }
            }
        })
        observers.append(nc.addObserver(forName: ModelContext.didSave, object: nil, queue: .main) { _ in
            Task { @MainActor in SyncEngine.shared.localChange() }
        })
        syncSoon(5)
    }

    private func localChange() {
        guard Date() > quietUntil else { return }      // our own saves while bringing changes in
        syncSoon(20)
    }

    func syncSoon(_ seconds: Double) {
        guard service != .off, connected else { return }
        soon?.cancel()
        soon = Task { @MainActor in
            if seconds > 0 { try? await Task.sleep(for: .seconds(seconds), tolerance: .seconds(max(1, seconds * 0.1))) }
            guard !Task.isCancelled else { return }
            // Its own task, so a later "sync soon" can't cut a sync off halfway.
            Task { @MainActor in await SyncEngine.shared.syncNow() }
        }
    }

    func syncNow() async {
        guard service != .off, connected else { return }
        if busy { again = true; return }
        busy = true
        repeat {
            again = false
            do {
                try await runOnce()
                problem = nil
                lastSync = Date()
            } catch {
                if !Self.isCancel(error) { problem = describe(error) }
            }
        } while again
        busy = false
    }

    private func makeCloud(_ s: SyncService) -> any SyncCloud {
        if s == .google { return GoogleDriveSync() }
        return DropboxSync()
    }

    // MARK: One sync

    private func runOnce() async throws {
        let span = PilotPerf.begin("Sync"); defer { PilotPerf.end(span) }
        let svc = service
        let cloud = makeCloud(svc)
        let model = AppModel.shared
        model.prepareStorage()
        guard let context = model.context else { return }

        // 1. The other Macs' files (downloading only the ones that changed).
        let files = try await cloud.list()
        let mine = files.first { $0.name == fileName }
        let others = files.filter { $0.name.hasPrefix("mac-") && $0.name.hasSuffix(".json") && $0.name != fileName }
        var tags = loadTags(svc)
        var remote: [SyncFile] = []
        var macs: [OtherMac] = []
        for f in others {
            let cached = cacheFolder(svc).appendingPathComponent(f.name)
            var data: Data? = tags[f.name] == f.tag ? (try? Data(contentsOf: cached)) : nil
            if data == nil {
                let fresh = try await cloud.download(f)
                try? fresh.write(to: cached, options: .atomic)
                tags[f.name] = f.tag
                data = fresh
            }
            if let data, let file = try? JSONDecoder().decode(SyncFile.self, from: data) {
                remote.append(file)
                macs.append(OtherMac(id: f.name, name: file.name, written: SyncTime.date(file.written), file: f))
            }
        }
        saveTags(tags.filter { k, _ in others.contains { $0.name == k } }, svc)
        guard svc == service else { return }          // you switched services meanwhile
        otherMacs = macs.sorted { $0.written > $1.written }

        // 2. What's changed on this Mac since last time.
        let firstTime = !FileManager.default.fileExists(atPath: Self.ledgerURL.path)
        let joining = firstTime && !remote.isEmpty      // a new Mac: the cloud's settings win
        var ledger = Self.loadLedger()
        let now = SyncTime.now
        var local = LocalState(context: context, settings: settingsToo)
        let kinds = SyncKind.allCases.filter { $0 != .setting || settingsToo }
        for kind in kinds {
            var entries = ledger.entries[kind.rawValue] ?? [:]
            let here = local.records[kind] ?? [:]
            for (id, r) in here where entries[id]?.h != r.h {
                entries[id] = SyncLedgerEntry(h: r.h, s: joining ? 0 : max(now, (entries[id]?.s ?? 0) + 1))
            }
            for (id, e) in entries where !e.h.isEmpty && here[id] == nil {
                entries[id] = SyncLedgerEntry(h: "", s: max(now, e.s + 1))
            }
            ledger.entries[kind.rawValue] = entries
        }

        // 3. Merge: for each item, the newest change wins.
        var merged: [String: [String: SyncRecord]] = [:]
        var changes: [SyncKind: [String: SyncRecord]] = [:]
        for kind in kinds {
            let here = local.records[kind] ?? [:]
            var m: [String: SyncRecord] = [:]
            for (id, e) in ledger.entries[kind.rawValue] ?? [:] {
                m[id] = SyncRecord(s: e.s, h: e.h, d: e.h.isEmpty ? nil : here[id]?.d)
            }
            for file in remote {
                for (id, r) in file.records[kind.rawValue] ?? [:] {
                    if let cur = m[id], !(r.s > cur.s || (r.s == cur.s && r.h > cur.h)) { continue }
                    m[id] = r
                }
            }
            merged[kind.rawValue] = m
            var entries = ledger.entries[kind.rawValue] ?? [:]
            for (id, r) in m {
                let mineNow = entries[id]
                if r.h != (mineNow?.h ?? "") { changes[kind, default: [:]][id] = r }
                else if let e = mineNow, r.s > e.s { entries[id] = SyncLedgerEntry(h: e.h, s: r.s) }
            }
            ledger.entries[kind.rawValue] = entries
        }

        // 4. Bring the winners in. Settings wait for the next time Pilot Mail opens.
        quietUntil = Date().addingTimeInterval(5)
        let brought = local.apply(changes, context: context, model: model)
        quietUntil = Date().addingTimeInterval(5)
        for (kind, recs) in changes where kind != .setting {
            for (id, r) in recs where brought.contains("\(kind.rawValue)|\(id)") {
                ledger.entries[kind.rawValue, default: [:]][id] = SyncLedgerEntry(h: r.h, s: r.s)
            }
        }
        lastArrived = brought.count
        let waiting = settingsToo ? (changes[.setting] ?? [:]) : [:]
        Self.saveWaiting(waiting)
        settingsWaiting = Self.waitingKeyCount(waiting)

        // 5. Forget deletions older than a year. (8.6) Was 90 days: a Mac left off for longer could bring
        // back things you had deleted.
        let cutoff = now - 365 * 24 * 3600 * 1000
        for k in Array(merged.keys) { merged[k] = merged[k]?.filter { !($0.value.h.isEmpty && $0.value.s < cutoff) } }
        for k in Array(ledger.entries.keys) { ledger.entries[k] = ledger.entries[k]?.filter { !($0.value.h.isEmpty && $0.value.s < cutoff) } }
        Self.saveLedger(ledger)

        // 6. Send this Mac's file, if anything in it changed.
        let fingerprint = SyncCoding.hash(SyncCoding.text(merged) ?? "")
        if fingerprint != ledger.uploaded || mine == nil {
            let file = SyncFile(device: Self.deviceID, name: Self.deviceName, written: now, records: merged)
            try await cloud.upload(name: fileName, data: try JSONEncoder().encode(file), replacing: mine)
            ledger.uploaded = fingerprint
            Self.saveLedger(ledger)
        }
    }

    // MARK: Connecting

    func connectGoogle() async throws { try await SyncAuth.shared.connectGoogle(); afterConnect() }
    func connectDropbox() async throws { try await SyncAuth.shared.connectDropbox(); afterConnect() }
    func finishDropboxCode(_ code: String) async throws { try await SyncAuth.shared.finishDropboxCode(code); afterConnect() }

    private func afterConnect() {
        connected = true
        problem = nil
        Task { await refreshAccountName() }
        syncSoon(0)
    }

    func disconnect() {
        SyncAuth.shared.disconnect(service)
        connected = false
        accountName = nil
        otherMacs = []
        problem = nil
    }

    func refreshAccountName() async {
        guard connected else { accountName = nil; return }
        accountName = service == .google ? await GoogleDriveSync.whoAmI() : await DropboxSync.whoAmI()
    }

    /// Deletes a Mac's sync file (for a Mac you don't have any more).
    func remove(_ mac: OtherMac) async {
        let cloud = makeCloud(service)
        do {
            try await cloud.delete(mac.file)
            otherMacs.removeAll { $0.id == mac.id }
            try? FileManager.default.removeItem(at: cacheFolder(service).appendingPathComponent(mac.file.name))
        } catch { problem = describe(error) }
    }

    /// Quits and reopens Pilot Mail, so settings from your other Macs take effect.
    func restartToApply() {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        BackgroundMode.shared.reallyQuit = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    // MARK: Problems, in plain words

    static func isCancel(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let e = error as? AuthError, case .cancelled = e { return true }
        return (error as? ASWebAuthenticationSessionError)?.code == .canceledLogin
    }

    func describe(_ error: Error) -> String {
        if let e = error as? SyncCloudError, case .http(let code, let text) = e {
            if text.contains("missing_scope") {
                return "Your Dropbox app is missing a permission. In the Dropbox App Console → Permissions, tick files.metadata.read, files.content.read and files.content.write, click Submit, then Disconnect and connect again."
            }
            if text.contains("accessNotConfigured") || text.contains("has not been used") || text.contains("is disabled") {
                return "The Google Drive API isn't turned on yet for your Google Cloud project. Use the link below, click Enable, wait a minute, then click Sync Now."
            }
            if code == 401 { return "The connection has run out. Click Disconnect, then connect again." }
        }
        if let e = error as? AuthError, case .http(let text) = e {
            if text.contains("redirect_uri") {
                return "Dropbox didn't recognise the return link. Check that pilotmail-dropbox://auth is in your app's Redirect URIs, or use Connect with a code instead."
            }
            return "Sign-in didn't finish: \(text.prefix(200))"
        }
        if (error as NSError).domain == NSURLErrorDomain {
            return "Couldn't reach \(service.title). Check your internet connection; it'll try again by itself."
        }
        return error.localizedDescription
    }
}
