import SwiftUI
import SwiftData

/// Where your to-dos, tags, projects and merges are stored (on this Mac).
enum PilotStore {
    /// Set if your saved data couldn't be opened; the main window explains it.
    @MainActor static var problem: String?

    @MainActor static let container: ModelContainer = {
        let schema = Schema([PilotTag.self, Project.self, TodoItem.self, ConversationMeta.self, MergeGroup.self])
        let config = ModelConfiguration("PilotMail2", schema: schema)
        do { return try ModelContainer(for: schema, configurations: config) }
        catch {
            // Don't crash and don't touch the file: run on a temporary store and say so.
            // Your saved data is still there for the next launch (or an update that fixes it).
            problem = "Pilot Mail couldn't open your saved to-dos and projects (\(error.localizedDescription)). "
                + "Nothing has been deleted. Changes made now won't be kept — quit and reopen to try again."
            let temp = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            if let c = try? ModelContainer(for: schema, configurations: temp) { return c }
            fatalError("Couldn't open Pilot Mail's data: \(error)")
        }
    }()
}

@main
struct PilotMailApp: App {
    // (7.6) Settings that arrived from your other Macs go in first, before anything reads them.
    private let syncSettingsApplied = SyncEngine.applyWaitingSettings()
    @State private var model = AppModel.shared
    @AppStorage("showMenuBar") private var showMenuBar = true
    @NSApplicationDelegateAdaptor(PilotAppDelegate.self) private var appDelegate
    @State private var background = BackgroundMode.shared

    init() {
        // Turn on the system-wide quick-capture shortcut as soon as the app starts.
        QuickCapture.shared.install(model: AppModel.shared)
        SyncEngine.shared.start()          // (7.6) does nothing until you turn sync on
        PilotMapBridge.shared.start(model: AppModel.shared)
    }

    var body: some Scene {
        // "main" lets the menu bar companion reopen this window if you close it.
        WindowGroup(id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 720, minHeight: 520)   // columns fold away to fit (see MailView)
                .themedWindow()
        }
        .modelContainer(PilotStore.container)
        .commands {
            // View → Show/Hide Toolbar and Customize Toolbar…
            ToolbarCommands()
            CommandGroup(after: .newItem) {
                Button("Quick Capture To-do…") { QuickCapture.shared.show() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
            }
            CommandMenu("Day") {
                Button("Plan My Day…") { DayRhythm.shared.show(.morning) }
                Button("Wrap Up the Day…") { DayRhythm.shared.show(.evening) }
                Button("Weekly Review…") { WeeklyReview.shared.open() }       // (8.1)
                Divider()
                Button("Focus Mode") { PilotFocus.shared.open() }
            }
        }

        // Each message you write opens in its own window.
        WindowGroup("New Message", for: ComposeDraft.self) { $draft in
            if let d = draft {
                ComposeView(draft: d).environment(model).themedWindow()
            }
        }
        .defaultSize(width: ComposeView.comfortableWidth, height: 660)      // (7.9) wide enough for every button

        // The menu bar companion: timer, next event, your one thing, today's picks, quick add.
        // (5.5) Always there while Pilot Mail is tucked away in the menu bar, so you can get back to it.
        MenuBarExtra(isInserted: Binding(get: { showMenuBar || background.enabled }, set: { showMenuBar = $0 })) {
            CompanionView()
                .environment(model)
                .modelContainer(PilotStore.container)
        } label: {
            MenuBarLabel().environment(model)
        }
        .menuBarExtraStyle(.window)

        // Attachment Hub window (⌘⇧A)
        WindowGroup(id: "attachmentHub") {
            AttachmentHubView()
                .environment(model)
                .themedWindow()
        }
        .defaultSize(width: 900, height: 650)

        Settings {
            SettingsView()
                .environment(model)
                .environment(ContactBook.shared)
                .modelContainer(PilotStore.container)
                .themedWindow()
        }
    }
}
