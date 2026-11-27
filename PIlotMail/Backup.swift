import SwiftUI
import AppKit
import SwiftData
import UniformTypeIdentifiers

// MARK: - Back up and restore (8.1)
//
// One file holding everything you've made in Pilot Mail: to-dos, tags, projects, what you've done to each
// conversation (reminders, notes, set aside…), merged conversations, and your settings (VIPs, blocked senders,
// templates, signatures, Calm Mail, quiet times…). Uses the same records as Sync, so a backup from any version
// since 7.6 can be read.
//
// Not in it: your mail (it's on Gmail or iCloud already), passwords and sign-ins (macOS keeps those in your
// Keychain, so you sign in again after restoring on a new Mac), and things this Mac works out for itself.

struct PilotBackupFile: Codable {
    var app = "Pilot Mail"
    var version = 1
    var made: Date
    var mac: String
    /// "todo", "tag", "project", "meta", "group" → id → the item, as Sync writes it.
    var records: [String: [String: String]]
    var settings: [String: PlistValue]

    var counts: (todos: Int, tags: Int, projects: Int, conversations: Int, settings: Int) {
        (records["todo"]?.count ?? 0, records["tag"]?.count ?? 0, records["project"]?.count ?? 0,
         records["meta"]?.count ?? 0, settings.count)
    }
}

@MainActor
@Observable
final class Backup {
    static let shared = Backup()
    static let autoKey = "autoBackupOn"
    private static let lastKey = "lastAutoBackup"
    /// How many automatic backups to keep.
    static let keep = 6

    var autoOn: Bool = UserDefaults.standard.object(forKey: Backup.autoKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoOn, forKey: Backup.autoKey) }
    }
    private(set) var lastAuto: Date? = UserDefaults.standard.object(forKey: Backup.lastKey) as? Date
    var message: String?

    /// Settings that are this Mac's own and shouldn't move: accounts (you add them again, with their sign-ins),
    /// the sync connection, window sizes and caches.
    private static let notBackedUp: Set<String> = ["accounts", Backup.lastKey, "problemsUnseen", "featureTrackingSince"]
    /// This Mac's own lists that are still worth keeping on a new Mac.
    private static let alsoBackedUp: Set<String> = ["contactBook", "contactForgotten", "waitingOn", "dismissedWaiting", "focusRecords", "completedEvents"]

    /// The folder for automatic backups (inside Pilot Mail's own folder, so Time Machine and Migration Assistant copy it).
    static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PilotMail/Backups", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    // MARK: Making a backup

    func make(context: ModelContext) -> PilotBackupFile {
        let state = LocalState(context: context, settings: false)
        var records: [String: [String: String]] = [:]
        for (kind, items) in state.records where kind != .setting {
            records[kind.rawValue] = items.mapValues(\.d)
        }
        var settings: [String: PlistValue] = [:]
        if let id = Bundle.main.bundleIdentifier, let domain = UserDefaults.standard.persistentDomain(forName: id) {
            for (key, value) in domain where !Self.notBackedUp.contains(key)
                && (SyncSettingsList.syncs(key) || Self.alsoBackedUp.contains(key)) {
                if let pv = PlistValue(value) { settings[key] = pv }
            }
        }
        return PilotBackupFile(made: Date(), mac: SyncEngine.deviceName, records: records, settings: settings)
    }

    func write(_ file: PilotBackupFile, to url: URL) throws {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        try enc.encode(file).write(to: url, options: .atomic)
    }

    static func fileName(_ date: Date = Date()) -> String {
        "Pilot Mail Backup \(date.formatted(.iso8601.year().month().day())).json"
    }

    /// Back Up Now…: you choose where (Documents, Dropbox, an external drive…).
    func backUpNow(context: ModelContext) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = Self.fileName()
        panel.message = "Save a copy somewhere other than this Mac's own drive, like Dropbox, Google Drive or a USB drive, so it's safe if the Mac isn't."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let file = make(context: context)
            try write(file, to: url)
            let c = file.counts
            message = "Backed up \(c.todos) to-dos, \(c.projects) projects, \(c.tags) tags and \(c.settings) settings to \(url.lastPathComponent)."
        } catch {
            message = "Couldn't save the backup: \(error.localizedDescription)"
            ProblemLog.shared.note("Backup", message)
        }
    }

    /// Once a week, when Pilot Mail opens: a backup in its own folder, keeping the last few.
    func autoBackupIfDue(context: ModelContext?) {
        guard autoOn, let context else { return }
        if let last = lastAuto, Date().timeIntervalSince(last) < 7 * 86400 { return }
        do {
            try write(make(context: context), to: Self.folder.appendingPathComponent(Self.fileName()))
            lastAuto = Date()
            UserDefaults.standard.set(lastAuto, forKey: Self.lastKey)
            prune()
        } catch {
            ProblemLog.shared.note("Backup", "The weekly backup didn't save: \(error.localizedDescription)")
        }
    }

    private func prune() {
        let fm = FileManager.default
        let files = ((try? fm.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }      // names carry the date, newest first
        for old in files.dropFirst(Self.keep) { try? fm.trashItem(at: old, resultingItemURL: nil) }
    }

    // MARK: Restoring

    func read(_ url: URL) throws -> PilotBackupFile {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let file = try dec.decode(PilotBackupFile.self, from: Data(contentsOf: url))
        guard file.app == "Pilot Mail" else { throw CocoaError(.fileReadCorruptFile) }
        return file
    }

    /// Puts a backup's items back. Items that are in the backup come back as they were then; anything you've made
    /// since stays. Nothing is deleted. Settings take effect when Pilot Mail restarts.
    func restore(_ file: PilotBackupFile, context: ModelContext, model: AppModel) {
        var state = LocalState(context: context, settings: false)
        var changes: [SyncKind: [String: SyncRecord]] = [:]
        let now = SyncTime.now
        for (kindName, items) in file.records {
            guard let kind = SyncKind(rawValue: kindName), kind != .setting else { continue }
            changes[kind] = items.mapValues { SyncRecord(s: now, h: SyncCoding.hash($0), d: $0) }
        }
        _ = state.apply(changes, context: context, model: model)
        let d = UserDefaults.standard
        for (key, value) in file.settings where !Self.notBackedUp.contains(key) {
            d.set(value.object, forKey: key)
        }
        let c = file.counts
        message = "Restored \(c.todos) to-dos, \(c.projects) projects, \(c.tags) tags and \(c.settings) settings from \(file.made.formatted(date: .abbreviated, time: .shortened)). Restart Pilot Mail to use the restored settings."
    }
}

// MARK: - Settings → Backup

struct BackupSettings: View {
    @Environment(AppModel.self) private var model
    private var context: ModelContext { model.context ?? PilotStore.container.mainContext }
    @Bindable var backup = Backup.shared
    @State private var pending: (url: URL, file: PilotBackupFile)?
    @State private var restored = false
    @State private var readError: String?

    var body: some View {
        Form {
            Section {
                HStack {
                    Button("Back Up Now…") { backup.backUpNow(context: context) }
                        .buttonStyle(.borderedProminent)
                    Button("Restore from a Backup…") { chooseBackup() }
                }
                if let m = backup.message {
                    Text(m).font(.callout)
                    if restored {
                        Button("Restart Pilot Mail Now") { SyncEngine.shared.restartToApply() }
                    }
                }
                if let readError { Text(readError).font(.callout).foregroundStyle(.red) }
                Text("A backup is one small file with your to-dos, projects, tags, reminders and notes on conversations, merged conversations, and your settings: VIPs, blocked senders, templates, signatures, Calm Mail, quiet times and the rest. Your mail isn't in it; it's already safe on Gmail and iCloud. Neither are passwords: after restoring on a new Mac, you sign in to your accounts again.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Backup")
            }

            Section {
                Toggle("Back up automatically once a week", isOn: $backup.autoOn)
                LabeledContent("Last automatic backup") {
                    Text(backup.lastAuto.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Not yet. It happens the next time Pilot Mail opens")
                }
                Button("Show Automatic Backups in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([Backup.folder])
                }
                Text("Pilot Mail keeps the last \(Backup.keep), inside its own folder on this Mac. Time Machine and Migration Assistant copy them along with everything else. For a copy that's safe if this Mac isn't, use Back Up Now… and save it to Dropbox, Google Drive or a USB drive every so often.")
                    .font(.caption).foregroundStyle(.secondary)
            } header: {
                Text("Automatic backups")
            }

            Section("Moving to a new Mac") {
                Text("**Easiest:** when you set up the new Mac, use Migration Assistant to bring everything from this one. Pilot Mail, its data and your sign-ins all come across. Then install Xcode, open your PilotMail project and press Run once.")
                    .font(.callout)
                Text("**Starting fresh instead:** copy your PilotMail project folder (from Documents) to the new Mac, including Config.swift. Install Xcode, open the project and press Run. In Pilot Mail, add your accounts again, then Settings → Backup → Restore from a Backup… and pick your newest backup. If you use Sync, connect it again in Settings → Sync: your to-dos come back from Dropbox or Google Drive too.")
                    .font(.callout)
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
                            titleVisibility: .visible) {
            Button("Restore") {
                if let p = pending {
                    backup.restore(p.file, context: context, model: model)
                    restored = true
                }
                pending = nil
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text("To-dos, projects and settings in the backup go back to how they were then. Anything you've added since stays. Nothing is deleted. Restoring settings needs a restart afterwards.")
        }
    }

    private var confirmTitle: String {
        guard let p = pending else { return "" }
        let c = p.file.counts
        return "Restore the backup from \(p.file.made.formatted(date: .abbreviated, time: .shortened)), made on \(p.file.mac)? It has \(c.todos) to-dos, \(c.projects) projects, \(c.tags) tags and \(c.settings) settings."
    }

    private func chooseBackup() {
        readError = nil
        restored = false
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.directoryURL = Backup.folder
        panel.message = "Choose a Pilot Mail backup (a file called \"Pilot Mail Backup …\")."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            pending = (url, try backup.read(url))
        } catch {
            readError = "That doesn't look like a Pilot Mail backup, or it's damaged."
        }
    }
}
