import SwiftUI

/// Settings window (⌘,): accounts, tags, projects, calendars, privacy.
struct SettingsView: View {
    var body: some View {
        TabView {
            InsightsView().tabItem { Label("Insights", systemImage: "chart.bar.xaxis") }
            AccountsSettings().tabItem { Label("Accounts", systemImage: "person.crop.circle") }
            ComposeSettings().tabItem { Label("Compose", systemImage: "square.and.pencil") }
            CalmMailSettings().tabItem { Label("Calm Mail", systemImage: "leaf") }
            SwipeSettingsView().tabItem { Label("Swipes", systemImage: "hand.draw") }
            FocusSettings().tabItem { Label("Focus", systemImage: "scope") }
            DaySettings().tabItem { Label("Day", systemImage: "sun.horizon") }
            AppearanceSettings().tabItem { Label("Appearance", systemImage: "paintpalette") }
            CaptureSettings().tabItem { Label("Capture", systemImage: "square.and.arrow.down.on.square") }
            TagsSettings().tabItem { Label("Tags", systemImage: "tag") }
            ProjectsSettings().tabItem { Label("Projects", systemImage: "folder") }
            ScrollView { CalendarToggles().padding() }.tabItem { Label("Calendars", systemImage: "calendar") }
            PrivacySettings().tabItem { Label("Privacy", systemImage: "hand.raised") }
        }
        .frame(width: 960, height: 660)
    }
}

struct AccountsSettings: View {
    @Environment(AppModel.self) private var model
    @State private var showAddIMAP = false
    var body: some View {
        @Bindable var model = model
        Form {
            Section("Mail accounts") {
                ForEach($model.accounts) { $a in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            ColorMenu(hex: $a.colorHex)
                            Text(a.email).font(.headline)
                            Text(a.imap?.provider ?? "Google")
                                .font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                                .background(.quaternary, in: Capsule())
                            Spacer()
                            Toggle("In unified view", isOn: $a.includeInUnified).toggleStyle(.checkbox)
                            Button("Remove", role: .destructive) { model.removeAccount(a.email) }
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
            Section("Email display") {
                Toggle("Always load remote images in emails", isOn: $alwaysLoadRemote)
                Text("Off is safer: many marketing emails use invisible images to track when and where you open them. When it's off, each email shows a “Load images” button.")
                    .font(.caption).foregroundStyle(.secondary)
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

extension Color {
    /// "#RRGGBB" for saving a color you picked.
    var hexString: String {
        let c = NSColor(self).usingColorSpace(.sRGB) ?? .gray
        return String(format: "#%02X%02X%02X", Int(round(c.redComponent * 255)), Int(round(c.greenComponent * 255)), Int(round(c.blueComponent * 255)))
    }
}
