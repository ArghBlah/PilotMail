import SwiftUI
import AppKit

// MARK: - Settings → Sync (7.6)

struct SyncSettings: View {
    @State private var engine = SyncEngine.shared
    @AppStorage(SyncAuth.dropboxKeyDefault) private var dropboxKey = ""
    @State private var working = false
    @State private var message: String?
    @State private var pastedCode = ""
    @State private var codeOpen = false

    var body: some View {
        Form {
            Section {
                Text("Keep your to-dos, projects, tags, reminders and settings the same on all your Macs, through your own Google Drive or Dropbox. It's free, and your things don't go anywhere else.")
                    .font(.callout)
                PilotSegments(selection: Binding(get: { engine.service }, set: { engine.service = $0; message = nil }),
                              options: SyncService.allCases.map { ($0, $0.title) })
            }
            switch engine.service {
            case .off:
                Section {
                    Text("Sync is off. Choose Google Drive or Dropbox above to start. Turn it on on each Mac, with the same account.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            case .google: googleSection
            case .dropbox: dropboxSection
            }
            if engine.service != .off && engine.connected {
                statusSection(engine)
                macsSection
                whatSection
            }
        }
        .formStyle(.grouped)
        .task(id: engine.service) { await engine.refreshAccountName() }
    }

    // MARK: Google Drive

    @ViewBuilder private var googleSection: some View {
        Section("Google Drive") {
            if engine.connected {
                connectedRow
                Text("The files go in a hidden folder in your Drive that only Pilot Mail can open. It can't see any of your other files.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("One-time setup (free): turn on the Google Drive API for the Google Cloud project your Pilot Mail sign-in uses. Then connect, and pick the Google account to keep the files in. It can be any of your accounts, but use the same one on every Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Link("Open the Google Drive API page", destination: URL(string: "https://console.cloud.google.com/apis/library/drive.googleapis.com")!)
                    Spacer()
                    Button(working ? "Connecting…" : "Connect Google Drive…") { run { try await engine.connectGoogle() } }
                        .disabled(working)
                }
            }
            problemText
        }
    }

    // MARK: Dropbox

    @ViewBuilder private var dropboxSection: some View {
        Section("Dropbox") {
            if engine.connected {
                connectedRow
                Text("The files go in Dropbox → Apps → your app's name. Leave them there. If they're deleted, each Mac simply writes its own again.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("One-time setup (free, about 5 minutes): make your own Dropbox app key in the Dropbox App Console. The steps are in the 7.6 guide. Use the same key on every Mac.")
                    .font(.caption).foregroundStyle(.secondary)
                TextField("Dropbox app key", text: $dropboxKey)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Link("Open the Dropbox App Console", destination: URL(string: "https://www.dropbox.com/developers/apps")!)
                    Spacer()
                    Button(working ? "Connecting…" : "Connect Dropbox…") { run { try await engine.connectDropbox() } }
                        .disabled(working || dropboxKey.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                DisclosureGroup("Connect with a code instead", isExpanded: $codeOpen) {
                    Text("If Dropbox can't send you back to Pilot Mail: click Get a Code, allow Pilot Mail in your browser, copy the code Dropbox shows, paste it here, then click Finish.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Get a Code") {
                            do { try SyncAuth.shared.startDropboxCode(); message = nil } catch { message = engine.describe(error) }
                        }
                        .disabled(dropboxKey.trimmingCharacters(in: .whitespaces).isEmpty)
                        TextField("Paste the code", text: $pastedCode).textFieldStyle(.roundedBorder)
                        Button("Finish") {
                            let code = pastedCode
                            run { try await engine.finishDropboxCode(code); pastedCode = "" }
                        }
                        .disabled(working || pastedCode.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            problemText
        }
    }

    private var connectedRow: some View {
        HStack {
            Label(engine.accountName.map { "Connected to \($0)" } ?? "Connected", systemImage: "checkmark.circle.fill")
                .foregroundStyle(Color.green)
            Spacer()
            Button("Disconnect") { engine.disconnect() }
                .help("Stops syncing on this Mac. Nothing is deleted, here or in the cloud.")
        }
    }

    @ViewBuilder private var problemText: some View {
        if let message {
            Text(message).font(.caption).foregroundStyle(Color.orange)
        }
    }

    // MARK: Status

    @ViewBuilder private func statusSection(_ engine: SyncEngine) -> some View {
        @Bindable var engine = engine
        Section("Status") {
            HStack(spacing: 8) {
                if engine.busy {
                    ProgressView().controlSize(.small)
                    Text("Syncing…")
                } else if let p = engine.problem {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Color.orange)
                    Text(p).lineLimit(4)
                } else if let last = engine.lastSync {
                    Image(systemName: "checkmark.circle").foregroundStyle(Color.green)
                    Text("Synced \(Text(last, style: .relative)) ago")
                    if engine.lastArrived > 0 { Text("· \(engine.lastArrived) changes came in").foregroundStyle(.secondary) }
                } else {
                    Text("Not synced yet")
                }
                Spacer()
                Button("Sync Now") { Task { await engine.syncNow() } }
                    .disabled(engine.busy)
            }
            Text("Syncs every 2 minutes, soon after you change something, and when you come back to Pilot Mail.")
                .font(.caption).foregroundStyle(.secondary)
            if engine.settingsWaiting > 0 {
                HStack {
                    Image(systemName: "arrow.clockwise.circle").foregroundStyle(Color.accentColor)
                    Text(engine.settingsWaiting == 1 ? "A setting from your other Mac is ready. It takes effect when Pilot Mail restarts."
                         : "\(engine.settingsWaiting) settings from your other Mac are ready. They take effect when Pilot Mail restarts.")
                    Spacer()
                    Button("Restart Now") { engine.restartToApply() }
                }
            }
            Toggle("Sync settings too", isOn: $engine.settingsToo)
            Text("Your choices in Settings, and lists like VIPs, blocked and allowed senders, Screener choices, receipts and newsletters. Settings from another Mac take effect the next time Pilot Mail opens.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Other Macs

    @ViewBuilder private var macsSection: some View {
        Section("Your other Macs") {
            if engine.otherMacs.isEmpty {
                Text("None yet. Turn on sync on your other Mac with the same \(engine.service.title) account, and it shows up here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(engine.otherMacs) { mac in
                HStack {
                    Image(systemName: "desktopcomputer")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(mac.name)
                        Text("Last synced \(mac.written.formatted(.relative(presentation: .named)))")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Remove…") { confirmRemove(mac) }.controlSize(.small)
                }
            }
            Text("This Mac: \(SyncEngine.deviceName)").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func confirmRemove(_ mac: SyncEngine.OtherMac) {
        let service = engine.service.title
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            let a = NSAlert()
            a.messageText = "Remove \(mac.name)?"
            a.informativeText = "Its sync file is deleted from \(service). Nothing on this Mac changes. If that Mac is still syncing, it just writes its file again, so use this for a Mac you don't have any more."
            a.addButton(withTitle: "Remove")
            a.addButton(withTitle: "Cancel")
            if a.runModal() == .alertFirstButtonReturn { await SyncEngine.shared.remove(mac) }
        }
    }

    // MARK: What syncs

    private var whatSection: some View {
        Section("What syncs") {
            Label("To-dos, with their steps, notes, reminders and time blocks", systemImage: "checklist")
            Label("Projects and tags", systemImage: "folder")
            Label("What you've done with conversations: reminders, set aside, done, tags, notes, merges", systemImage: "tray.full")
            Label("Settings and lists, if Sync settings too is on", systemImage: "gearshape")
            Text("Stays on each Mac: your mail accounts (sign in on each Mac; your mail itself is already on the mail servers), downloaded mail, focus history, ticked-off calendar events, and window sizes. If two Macs change the same to-do before syncing, the newer change wins.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: Helpers

    private func run(_ job: @escaping @MainActor () async throws -> Void) {
        working = true
        message = nil
        Task { @MainActor in
            do { try await job() } catch {
                if !SyncEngine.isCancel(error) { message = engine.describe(error) }
            }
            working = false
        }
    }
}
