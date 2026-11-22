import SwiftUI
import SwiftData

@main
struct PilotMailApp: App {
    @State private var model = AppModel()

    /// Version 2 keeps its data in a new store, so the first version's data can't get in the way.
    let container: ModelContainer = {
        let schema = Schema([PilotTag.self, Project.self, TodoItem.self, ConversationMeta.self, MergeGroup.self])
        let config = ModelConfiguration("PilotMail2", schema: schema)
        do { return try ModelContainer(for: schema, configurations: config) }
        catch { fatalError("Couldn't open Pilot Mail's data: \(error)") }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environment(model)
                .frame(minWidth: 1100, minHeight: 650)
                .themedWindow()
        }
        .modelContainer(container)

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
                .modelContainer(container)
                .themedWindow()
        }
    }
}
