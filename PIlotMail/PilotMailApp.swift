import SwiftUI
import SwiftData

/// Where your to-dos, tags, projects and merges are stored (on this Mac).
enum PilotStore {
    @MainActor static let container: ModelContainer = {
        let schema = Schema([PilotTag.self, Project.self, TodoItem.self, ConversationMeta.self, MergeGroup.self])
        let config = ModelConfiguration("PilotMail2", schema: schema)
        do { return try ModelContainer(for: schema, configurations: config) }
        catch { fatalError("Couldn't open Pilot Mail's data: \(error)") }
    }()
}

@main
struct PilotMailApp: App {
    @State private var model = AppModel.shared

    init() {
        // Turn on the system-wide quick-capture shortcut as soon as the app starts.
        QuickCapture.shared.install(model: AppModel.shared)
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .frame(minWidth: 1100, minHeight: 650)
                .themedWindow()
        }
        .modelContainer(PilotStore.container)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Quick Capture To-do…") { QuickCapture.shared.show() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
            }
        }

        // Each message you write opens in its own window.
        WindowGroup("New Message", for: ComposeDraft.self) { $draft in
            if let d = draft {
                ComposeView(draft: d).environment(model).themedWindow()
            }
        }
        .defaultSize(width: 680, height: 640)

        Settings {
            SettingsView()
                .environment(model)
                .modelContainer(PilotStore.container)
                .themedWindow()
        }
    }
}
