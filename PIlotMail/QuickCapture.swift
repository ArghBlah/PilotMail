import SwiftUI
import AppKit
import Carbon.HIToolbox
import AppIntents
import ServiceManagement

// MARK: - The global keyboard shortcut

/// The shortcut choices offered in Settings → Capture.
enum CaptureHotkey: String, CaseIterable, Identifiable {
    case ctrlOptT = "⌃⌥T", ctrlOptSpace = "⌃⌥Space", ctrlShiftSpace = "⌃⇧Space", optCmdJ = "⌥⌘J", off = "Off"
    var id: String { rawValue }

    var keyCode: UInt32? {
        switch self {
        case .ctrlOptT: return UInt32(kVK_ANSI_T)
        case .ctrlOptSpace, .ctrlShiftSpace: return UInt32(kVK_Space)
        case .optCmdJ: return UInt32(kVK_ANSI_J)
        case .off: return nil
        }
    }

    var modifiers: UInt32 {
        switch self {
        case .ctrlOptT, .ctrlOptSpace: return UInt32(controlKey | optionKey)
        case .ctrlShiftSpace: return UInt32(controlKey | shiftKey)
        case .optCmdJ: return UInt32(optionKey | cmdKey)
        case .off: return 0
        }
    }
}

/// Registers a keyboard shortcut that works in every app (no special permissions needed).
final class GlobalHotKey {
    static let shared = GlobalHotKey()
    var onPress: (() -> Void)?
    private var ref: EventHotKeyRef?
    private var handlerInstalled = false

    func register(_ key: CaptureHotkey) {
        if let ref { UnregisterEventHotKey(ref); self.ref = nil }
        guard let code = key.keyCode else { return }
        if !handlerInstalled {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                DispatchQueue.main.async { GlobalHotKey.shared.onPress?() }
                return noErr
            }, 1, &spec, nil, nil)
            handlerInstalled = true
        }
        let id = EventHotKeyID(signature: OSType(0x50494C54), id: 1)   // "PILT"
        RegisterEventHotKey(code, key.modifiers, id, GetApplicationEventTarget(), 0, &ref)
    }
}

// MARK: - The quick-capture box

/// A small floating box for typing a to-do from anywhere, like Spotlight.
@MainActor
final class QuickCapture {
    static let shared = QuickCapture()
    private var panel: CapturePanel?
    private weak var model: AppModel?
    private var lastClipboardCount = NSPasteboard.general.changeCount

    func install(model: AppModel) {
        self.model = model
        GlobalHotKey.shared.onPress = { [weak self] in
            MainActor.assumeIsolated { self?.show() }
        }
        applyHotkeySetting()
    }

    func applyHotkeySetting() {
        let raw = UserDefaults.standard.string(forKey: "captureHotkey") ?? CaptureHotkey.ctrlOptT.rawValue
        GlobalHotKey.shared.register(CaptureHotkey(rawValue: raw) ?? .ctrlOptT)
    }

    func show() {
        guard let model else { return }
        model.prepareStorage()
        // Note which app you were in, and offer anything you copied since the last capture.
        let front = NSWorkspace.shared.frontmostApplication
        let source = front?.localizedName
        let fromOtherApp = front != nil && front?.bundleIdentifier != Bundle.main.bundleIdentifier
        let pb = NSPasteboard.general
        let copied = pb.changeCount != lastClipboardCount ? pb.string(forType: .string) : nil
        lastClipboardCount = pb.changeCount

        let view = QuickCaptureView(source: fromOtherApp ? source : nil,
                                    copiedText: copied?.trimmingCharacters(in: .whitespacesAndNewlines),
                                    close: { [weak self] in self?.close() })
            .environment(model)
            .themedWindow()

        if panel == nil {
            let p = CapturePanel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 300),
                                 styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
            p.titleVisibility = .hidden
            p.titlebarAppearsTransparent = true
            p.isFloatingPanel = true
            p.level = .floating
            p.hidesOnDeactivate = false
            p.isReleasedWhenClosed = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel = p
        }
        let host = NSHostingView(rootView: view)
        host.sizingOptions = [.preferredContentSize]   // the box grows/shrinks with its contents
        panel?.contentView = host
        panel?.setContentSize(host.fittingSize)
        panel?.center()
        panel?.makeKeyAndOrderFront(nil)
    }

    func close() { panel?.orderOut(nil) }
}

/// A panel that can take typing without switching you away from the app you're in.
final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }   // Esc closes it
}

struct QuickCaptureView: View {
    @Environment(AppModel.self) private var model
    let source: String?
    let copiedText: String?
    let close: () -> Void

    @State private var title = ""
    @State private var notes = ""
    @State private var priority: Priority = .normal
    @State private var due: Date?
    @State private var projectID: String?
    @State private var usingCopied = false
    @State private var writing = false
    @State private var customOpen = false
    @State private var customDate = QuickTimes.morning(daysAhead: 1)
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Image(systemName: "checklist").foregroundStyle(.tint)
                Text("Quick to-do").font(.headline)
                if let source { Text("from \(source)").foregroundStyle(.secondary) }
                Spacer()
                if writing { ProgressView().controlSize(.small) }
            }

            TextField("What needs doing?", text: $title, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.title3)
                .lineLimit(1...3)
                .focused($focused)
                .onSubmit(save)
                .padding(11)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.75), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.09)))

            if let copied = copiedText, !copied.isEmpty {
                if usingCopied {
                    Text("“\(String(copied.prefix(240)))”").font(.caption).foregroundStyle(.secondary).lineLimit(3)
                } else {
                    Button { useCopied(copied) } label: {
                        Label("Use what you copied: “\(String(copied.prefix(60)))\(copied.count > 60 ? "…" : "")”", systemImage: "doc.on.clipboard")
                            .lineLimit(1)
                    }
                    .buttonStyle(.link)
                }
            }

            // Two short rows, so nothing can push the box wider than it is.
            HStack(spacing: 10) {
                Text("Priority").font(.callout).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                PilotSegments(selection: $priority, options: Priority.allCases.map { ($0, $0.label) }).fixedSize()
                Spacer(minLength: 0)
                Picker("", selection: $projectID) {
                    Text("No project").tag(String?.none)
                    ForEach(model.projects.filter { !$0.archived }) { Text($0.name).tag(Optional($0.id)) }
                }
                .labelsHidden()
                .frame(width: 150)
            }

            HStack(spacing: 10) {
                Text("Due").font(.callout).foregroundStyle(.secondary).frame(width: 56, alignment: .leading)
                Menu {
                    ForEach(QuickTimes.all, id: \.name) { qt in Button(qt.name) { due = qt.date; customOpen = false } }
                    Divider()
                    Button("Custom…") {
                        customDate = due ?? QuickTimes.morning(daysAhead: 1)
                        customOpen = true
                    }
                    if due != nil { Divider(); Button("No due date") { due = nil; customOpen = false } }
                } label: {
                    Text(due.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "None")
                        .lineLimit(1)
                }
                .frame(width: 200)
                if customOpen {
                    DatePicker("", selection: $customDate)
                        .labelsHidden()
                        .datePickerStyle(.stepperField)
                        .onChange(of: customDate) { due = customDate }
                        .onAppear { due = customDate }
                }
                Spacer(minLength: 0)
            }

            HStack {
                Text("Return to save · Esc to close").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", action: close)
                    .pilotGlassButtons(classic: .bordered)
                Button("Add to-do", action: save)
                    .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty || writing)
            }
        }
        .padding(18)
        .frame(width: 520, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onAppear { focused = true }
    }

    /// Turns copied text (a Slack message, a text, part of a web page) into a suggested to-do.
    private func useCopied(_ text: String) {
        usingCopied = true
        notes = text
        writing = true
        Task {
            let suggestion = await TaskWriter.suggest(text: text, subject: "", sender: source ?? "someone", highlighted: true)
            if title.isEmpty { title = suggestion }
            writing = false
            focused = true
        }
    }

    private func save() {
        let t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        var allNotes = notes.isEmpty ? "" : "“\(notes)”"
        if let source { allNotes += (allNotes.isEmpty ? "" : "\n\n") + "Captured from \(source) on \(Date().formatted(date: .abbreviated, time: .shortened))" }
        model.addTodo(title: t, notes: allNotes, priority: priority, due: due, projectID: projectID)
        close()
    }
}

// MARK: - Shortcuts app action (also powers the right-click menu)

/// "Add Pilot To-do" in the Shortcuts app. Turn it into a right-click Quick Action that works in
/// Messages, Slack and every other app: see Settings → Capture.
struct AddPilotTodoIntent: AppIntent {
    static var title: LocalizedStringResource = "Add Pilot To-do"
    static var description = IntentDescription("Adds a to-do to Pilot Mail. Long text is kept in the notes and summarized into a short title.")

    @Parameter(title: "Text") var text: String?
    @Parameter(title: "Due date") var due: Date?

    static var parameterSummary: some ParameterSummary {
        Summary("Add \(\.$text) to Pilot Mail") { \.$due }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let model = AppModel.shared
        model.prepareStorage()
        let clean = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // No text came through (e.g. the Text field was left as a placeholder): open the capture box instead.
        guard !clean.isEmpty else {
            QuickCapture.shared.show()
            return .result(dialog: "No text was passed in, so I opened the quick to-do box.")
        }

        var title = clean
        var notes = ""
        if clean.count > 90 || clean.contains("\n") {
            title = await TaskWriter.suggest(text: clean, subject: "", sender: "someone", highlighted: true)
            notes = "“\(clean)”"
        }
        notes += (notes.isEmpty ? "" : "\n\n") + "Captured with Shortcuts on \(Date().formatted(date: .abbreviated, time: .shortened))"
        model.addTodo(title: title, notes: notes, due: due)
        return .result(dialog: "Added: \(title)")
    }
}

/// Makes the action show up in Shortcuts and Spotlight automatically.
struct PilotShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: AddPilotTodoIntent(),
                    phrases: ["Add a to-do in \(.applicationName)", "Capture a to-do with \(.applicationName)"],
                    shortTitle: "Add To-do",
                    systemImageName: "checklist")
    }
}

// MARK: - Settings → Capture

struct CaptureSettings: View {
    @AppStorage("captureHotkey") private var hotkey: CaptureHotkey = .ctrlOptT
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Quick capture shortcut") {
                Picker("Shortcut", selection: $hotkey) {
                    ForEach(CaptureHotkey.allCases) { Text($0.rawValue).tag($0) }
                }
                .onChange(of: hotkey) { QuickCapture.shared.applyHotkeySetting() }
                Text("Press it in any app to open a small to-do box. Copy something first (⌘C) and the box offers to turn it into a to-do. You can also use ⇧⌘K inside Pilot Mail.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Try it now") { QuickCapture.shared.show() }
            }
            Section("Keep it ready") {
                Toggle("Open Pilot Mail when I log in", isOn: $openAtLogin)
                    .onChange(of: openAtLogin) {
                        do {
                            if openAtLogin { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginError = nil
                        } catch { loginError = error.localizedDescription }
                    }
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
                Text("The shortcut only works while Pilot Mail is running.").font(.caption).foregroundStyle(.secondary)
                BackgroundSettings()
            }
            Section("Sign-in codes") { SignInCodeSettings() }       // (6.1)
            Section("Right-click → Add to Pilot To-dos (one-time setup)") {
                VStack(alignment: .leading, spacing: 4) {
                    Text("1. Open the **Shortcuts** app and click **+** to make a new shortcut.")
                    Text("2. Search the actions for **Add Pilot To-do** and add it.")
                    Text("3. Click the **⚙︎ gear** (or **ⓘ**) at the top right and tick **Use as Quick Action** and **Services Menu**.")
                    Text("4. Set it to receive **Text** from **Quick Actions**. Then click the blue **Text** inside the Pilot action and choose **Shortcut Input**. This step matters: if it still says “Text”, nothing gets passed in.")
                    Text("5. Name it **Add to Pilot To-dos**.")
                    Text("Now select text in Messages, Slack or anywhere, right-click, and choose **Services → Add to Pilot To-dos**.")
                        .padding(.top, 4)
                }
                .font(.callout)
            }
        }
        .formStyle(.grouped)
    }
}
