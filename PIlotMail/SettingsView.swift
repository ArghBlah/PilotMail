import SwiftUI
import Contacts

// MARK: - Settings window (⌘,)
//
// (7.4) A sidebar of sections, like System Settings, instead of 16 tabs across the top (which no longer fit,
// and macOS greys out the ones that spill into the » menu). Sections with more than one page have switches at
// the top, named after the old tabs, so "Settings → Capture" in Pilot Mail's help still finds the right page.

struct SettingsPage: Identifiable, Hashable {
    let id: String
    let title: String
    let icon: String
    let parts: [String]
}

enum SettingsPages {
    static let all: [(group: String, pages: [SettingsPage])] = [
        ("Mail", [
            SettingsPage(id: "accounts", title: "Accounts", icon: "person.crop.circle", parts: ["Accounts"]),
            SettingsPage(id: "contacts", title: "Contacts", icon: "person.2", parts: ["Contacts"]),
            SettingsPage(id: "inbox", title: "Inbox", icon: "tray", parts: ["Calm Mail", "Notes", "Swipes"]),
            SettingsPage(id: "writing", title: "Writing", icon: "square.and.pencil", parts: ["Compose", "Templates"]),     // (7.8)
            SettingsPage(id: "safety", title: "Safety & Privacy", icon: "hand.raised", parts: ["Privacy", "Blocked & Allowed", "Visual Rules"]),
            SettingsPage(id: "keyboard", title: "Keyboard", icon: "keyboard", parts: ["Keyboard"])          // (7.9)
        ]),
        ("Your time", [
            SettingsPage(id: "day", title: "Your Day", icon: "sun.horizon", parts: ["Day", "Focus", "Quiet Times", "Notifications", "Weekly Review"]),     // (8.1)
            SettingsPage(id: "calendar", title: "Calendar & Travel", icon: "calendar", parts: ["Calendars", "Travel"]),
            SettingsPage(id: "todos", title: "To-dos & Capture", icon: "checklist", parts: ["Capture", "Tags", "Projects"])
        ]),
        ("Pilot Mail", [
            SettingsPage(id: "appearance", title: "Appearance", icon: "paintpalette", parts: ["Appearance"]),
            SettingsPage(id: "features", title: "Features", icon: "square.grid.2x2", parts: ["Features"]),     // (8.0)
            SettingsPage(id: "insights", title: "Insights", icon: "chart.bar.xaxis", parts: ["Insights"]),
            SettingsPage(id: "sync", title: "Sync", icon: "arrow.triangle.2.circlepath", parts: ["Sync"]),     // (7.6)
            SettingsPage(id: "backup", title: "Backup", icon: "externaldrive.badge.timemachine", parts: ["Backup"]),     // (8.1)
            SettingsPage(id: "problems", title: "Problems", icon: "exclamationmark.bubble", parts: ["Problems"])     // (8.1)
        ])
    ]

    static func page(_ id: String) -> SettingsPage {
        all.flatMap(\.pages).first { $0.id == id } ?? all[0].pages[0]
    }

    /// Opens Settings on a particular page (and part), e.g. from the "Automatic reply is on" reminder.
    static func show(_ id: String, part: String? = nil) {
        UserDefaults.standard.set(id, forKey: "settingsPage")
        if let part { UserDefaults.standard.set(part, forKey: "settingsPart.\(id)") }
    }
}

struct SettingsView: View {
    @AppStorage("settingsPage") private var pageID = "accounts"

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { Optional(pageID) }, set: { if let v = $0 { pageID = v } })) {
                ForEach(SettingsPages.all, id: \.group) { g in
                    Section(g.group) {
                        ForEach(g.pages) { p in Label(p.title, systemImage: p.icon).tag(p.id) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 190, ideal: 200, max: 240)
        } detail: {
            SettingsDetail(page: SettingsPages.page(pageID)).id(pageID)
        }
        .frame(width: 980, height: 680)
    }
}

/// One section: its switches (if it has more than one page), then the page.
private struct SettingsDetail: View {
    let page: SettingsPage
    @AppStorage private var part: String

    init(page: SettingsPage) {
        self.page = page
        _part = AppStorage(wrappedValue: page.parts[0], "settingsPart.\(page.id)")
    }

    var body: some View {
        let current = page.parts.contains(part) ? part : page.parts[0]
        VStack(spacing: 0) {
            if page.parts.count > 1 {
                HStack {
                    Spacer()
                    PilotSegments(selection: Binding(get: { current }, set: { part = $0 }),
                                  options: page.parts.map { ($0, $0) })
                    Spacer()
                }
                .padding(.vertical, 10)
                .background(Color.primary.opacity(0.025))
                Divider()
            }
            content(current)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(page.title)
    }

    @ViewBuilder private func content(_ part: String) -> some View {
        switch part {
        case "Accounts": AccountsSettings()
        case "Contacts": ContactManagerSettings()
        case "Calm Mail": CalmMailSettings()
        case "Notes": SelfNotesSettingsView()
        case "Swipes": SwipeSettingsView()
        case "Compose": ComposeSettings()
        case "Templates": TemplatesSettings()                    // (7.8)
        case "Keyboard": KeyboardSettings()                      // (7.9)
        case "Features": FeaturesSettings()                      // (8.0)
        case "Weekly Review": WeeklyReviewSettings()             // (8.1)
        case "Backup": BackupSettings()                          // (8.1)
        case "Problems": ProblemsSettings()                      // (8.1)
        case "Privacy": PrivacySettings()
        case "Blocked & Allowed": SenderRulesSettings()
        case "Visual Rules": VisualRuleBuilderSettings()
        case "Day": DaySettings()
        case "Focus": FocusSettings()
        case "Quiet Times": QuietTimesSettings()                 // (7.3)
        case "Notifications": NotificationSettings()
        case "Calendars": ScrollView { CalendarToggles().padding().frame(maxWidth: .infinity, alignment: .leading) }
        case "Travel": TravelSettings()                          // (6.2)
        case "Capture": CaptureSettings()
        case "Tags": TagsSettings()
        case "Projects": ProjectsSettings()
        case "Appearance": AppearanceSettings()
        case "Sync": SyncSettings()                              // (7.6)
        default: InsightsView()
        }
    }
}

struct AccountsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showAddIMAP = false
    @State private var keychainError: String? = Keychain.lastError
    var body: some View {
        @Bindable var model = model
        Form {
            if let keychainError {
                Section {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "key.slash.fill")
                            .foregroundStyle(.orange)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Keychain issue")
                                .font(.callout.weight(.semibold))
                            Text(keychainError)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Dismiss") {
                            Keychain.clearError()
                            self.keychainError = nil
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
            }
            Section("Mail accounts") {
                ForEach($model.accounts) { $a in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ColorMenu(hex: $a.colorHex)
                            Text(a.email).font(.headline)
                            Text(a.imap?.provider ?? "Google")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7).padding(.vertical, 2)
                                .background(Color.primary.opacity(0.06), in: Capsule())
                            Spacer()
                            Button("Remove", role: .destructive) { model.removeAccount(a.email) }
                                .controlSize(.small)
                        }
                        AccountDownloadRow(email: a.email)
                    }
                    .padding(.vertical, 4)
                }
                HStack {
                    Button("Add Google account…") { Task { await model.addAccount() } }
                    Button("Add iCloud account…") { showAddIMAP = true }
                }
            }
            // (8.0) Moved here from the sidebar.
            Section {
                ForEach($model.accounts) { $a in
                    Toggle(isOn: $a.includeInUnified) {
                        HStack(spacing: 6) {
                            Circle().fill(Color(hex: a.colorHex)).frame(width: 8, height: 8)
                            Text(a.email)
                        }
                    }
                }
            } header: {
                Text("Shown in the unified Inbox")
            } footer: {
                Text("The Inbox, Today and the other mail tabs mix mail from the accounts ticked here. Unticked accounts aren't removed: their folders are still in the sidebar under Folders.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showAddIMAP) { AddIMAPAccountSheet() }
    }
}

struct TagsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var color = pilotPalette[1]
    var body: some View {
        Form {
            Section("Your tags") {
                ForEach(model.tags) { t in TagRow(tag: t) }
                if model.tags.isEmpty { Text("No tags yet.").foregroundStyle(.secondary) }
            }
            Section("New tag") {
                HStack {
                    ColorMenu(hex: $color)
                    TextField("Name, e.g. waiting-on, urgent, client-x", text: $name).onSubmit(add)
                    Button("Add", action: add).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }
    private func add() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        model.createTag(n, colorHex: color)
        name = ""
    }
}

struct TagRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var tag: PilotTag
    var body: some View {
        HStack {
            ColorMenu(hex: $tag.colorHex)
            TextField("", text: $tag.name).onSubmit { model.save() }
            Spacer()
            Button(role: .destructive) { model.deleteTag(tag) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
        }
        .onChange(of: tag.colorHex) { model.save() }
    }
}

struct ProjectsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var name = ""
    @State private var color = pilotPalette[2]
    var body: some View {
        Form {
            Section("Projects") {
                ForEach(model.projects) { p in ProjectRow(project: p) }
                if model.projects.isEmpty { Text("No projects yet.").foregroundStyle(.secondary) }
            }
            Section("New project") {
                HStack {
                    ColorMenu(hex: $color)
                    TextField("Name", text: $name).onSubmit(add)
                    Button("Add", action: add).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .formStyle(.grouped)
    }
    private func add() {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        model.createProject(n, colorHex: color)
        name = ""
    }
}

struct ProjectRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var project: Project
    var body: some View {
        HStack {
            ColorMenu(hex: $project.colorHex)
            TextField("", text: $project.name).onSubmit { model.save() }
            Spacer()
            Toggle("Archived", isOn: $project.archived).toggleStyle(.checkbox)
            Button(role: .destructive) { model.deleteProject(project) } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
        }
        .onChange(of: project.colorHex) { model.save() }
        .onChange(of: project.archived) { model.save() }
    }
}

struct PrivacySettings: View {
    @AppStorage("alwaysLoadRemote") private var alwaysLoadRemote = false
    @State private var cacheSize = MessageCache.sizeDescription()
    var body: some View {
        Form {
            Section("Saved emails") {
                LabeledContent("Saved on this Mac", value: cacheSize)
                Text("Pilot Mail keeps a copy of conversations you've opened (and your newest inbox mail) so they open instantly. Copies not opened in 90 days are removed automatically.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Clear saved emails") { MessageCache.clearAll(); cacheSize = MessageCache.sizeDescription() }
            }
            // (5.4) Pictures: who you trust, and the copies saved on this Mac. Plain text reading.
            RemoteContentSettings()
            Section("Safety") {
                Text("Emails are shown with their own scripts switched off and links open in your browser. Saved copies stay in Pilot Mail's private folder on this Mac. To-do suggestions are written on your Mac by Apple Intelligence and never sent anywhere.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

/// A color swatch: pick from the palette, or any color with the color wheel.
struct ColorMenu: View {
    @Binding var hex: String
    var body: some View {
        HStack(spacing: 4) {
            Menu {
                ForEach(pilotPalette, id: \.self) { h in
                    Button(colorName(h)) { hex = h }
                }
            } label: {
                Circle().fill(Color(hex: hex)).frame(width: 14, height: 14)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            ColorPicker("", selection: Binding(get: { Color(hex: hex) }, set: { hex = $0.hexString }), supportsOpacity: false)
                .labelsHidden()
                .frame(width: 28)
        }
    }
}

// MARK: - Notifications settings

struct NotificationSettings: View {
    @AppStorage("notificationBatching") private var batching = false
    @AppStorage("notificationBatchInterval") private var interval = 300.0  // 5 minutes default
    @AppStorage("notificationBatchMaxSummary") private var maxSummary = 3

    var body: some View {
        Form {
            Section("Notification batching") {
                Toggle("Batch non-urgent notifications", isOn: $batching)
                    .help("When on, quiet and normal notifications are grouped together and delivered as summaries instead of individually. Urgent notifications (reminders, due now, time to leave) always come through immediately.")

                if batching {
                    Stepper("Batch interval: \(Int(interval / 60)) min", value: $interval, in: 60...3600, step: 60)
                        .help("How long to collect notifications before sending a summary. Longer = fewer interruptions.")
                    Stepper("Max per summary: \(maxSummary)", value: $maxSummary, in: 1...10)
                        .help("Maximum number of notifications to include in one summary. If reached, the summary is sent immediately.")
                }

                Text("Notification batching helps reduce interruption, which can be especially helpful for ADHD/autism. Urgent notifications (to-do reminders, calendar alerts, time to leave) always come through immediately regardless of this setting.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("System settings") {
                Link("Open System Settings → Notifications → Pilot Mail", destination: URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!)
                    .help("Use macOS system settings to control whether notifications show as banners, play sounds, appear in Notification Center, and whether they can break through Focus modes.")
                Text("Pilot Mail respects all system notification settings. Use the system settings to choose banner style, sounds, badges, and Focus mode behavior for each notification type.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}

extension Color {
    /// "#RRGGBB" for saving a color you picked.
    var hexString: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .gray
        return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}
