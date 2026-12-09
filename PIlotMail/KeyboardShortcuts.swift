import SwiftUI
import AppKit
import Combine

// MARK: - Customizable Keyboard Shortcuts (7.9+)
//
// A declarative list of every ⌘+key shortcut in the app. Each has an ID, default key, modifiers,
// and a human-readable name. Users can remap any of them in Settings → Keyboard.
// The actual key press handling stays in ContentView; this just stores/looks up the custom mapping.

/// A single customizable keyboard shortcut.
struct KeyboardShortcut: Identifiable {
    /// Stable ID used for storage and lookup.
    let id: String
    /// Human-readable name for the Settings UI.
    let name: String
    /// Category/group for organization in Settings.
    let category: String
    /// Default key (character).
    let defaultKey: String
    /// Default modifiers.
    let defaultModifiers: [NSEvent.ModifierFlags]
    /// Optional: the keyEquivalent string SwiftUI uses (for single-char keys).
    /// Computed from defaultKey + defaultModifiers when nil.
    var keyEquivalent: String?
    var keyEquivalentModifiers: EventModifiers?

    init(id: String, name: String, category: String, key: String, modifiers: [NSEvent.ModifierFlags] = [.command]) {
        self.id = id
        self.name = name
        self.category = category
        self.defaultKey = key
        self.defaultModifiers = modifiers
        // Build SwiftUI keyEquivalent from the default
        var mods: EventModifiers = []
        for m in modifiers {
            switch m {
            case .command: mods.insert(.command)
            case .shift: mods.insert(.shift)
            case .option: mods.insert(.option)
            case .control: mods.insert(.control)
            default: break
            }
        }
        self.keyEquivalentModifiers = mods
        self.keyEquivalent = key
    }

    /// Current effective key (custom or default).
    @MainActor
    func effectiveKey(using store: KeyboardShortcutStore) -> String {
        store.customKey(for: id) ?? defaultKey
    }

    /// Current effective modifiers (custom or default).
    @MainActor
    func effectiveModifiers(using store: KeyboardShortcutStore) -> [NSEvent.ModifierFlags] {
        store.customModifiers(for: id) ?? defaultModifiers
    }

    /// SwiftUI keyEquivalent for the current mapping.
    @MainActor
    func currentKeyEquivalent(using store: KeyboardShortcutStore) -> String {
        store.customKeyEquivalent(for: id) ?? keyEquivalent ?? defaultKey
    }

    /// SwiftUI keyEquivalentModifiers for the current mapping.
    @MainActor
    func currentKeyEquivalentModifiers(using store: KeyboardShortcutStore) -> EventModifiers {
        store.customKeyEquivalentModifiers(for: id) ?? keyEquivalentModifiers ?? .command
    }

    /// Display string for the current mapping (e.g. "⌘K", "⌘⇧F").
    @MainActor
    func displayString(using store: KeyboardShortcutStore) -> String {
        let key = effectiveKey(using: store)
        let mods = effectiveModifiers(using: store)
        var s = ""
        if mods.contains(.control) { s += "⌃" }
        if mods.contains(.option) { s += "⌥" }
        if mods.contains(.shift) { s += "⇧" }
        if mods.contains(.command) { s += "⌘" }
        s += key.uppercased()
        return s
    }
}

/// All customizable shortcuts in the app.
@MainActor
final class KeyboardShortcutStore: ObservableObject {
    static let shared = KeyboardShortcutStore()
    private let defaults = UserDefaults.standard
    private let prefix = "kb.shortcut."

    private var customKeys: [String: String] = [:]      // id -> key
    private var customModifiers: [String: [NSEvent.ModifierFlags]] = [:]  // id -> modifiers

    private init() {
        load()
    }

    // MARK: - All shortcuts

    /// The complete list of customizable shortcuts.
    let all: [KeyboardShortcut] = [
        // Navigation
        KeyboardShortcut(id: "go.mail", name: "Go to Mail", category: "Navigation", key: "1"),
        KeyboardShortcut(id: "go.todos", name: "Go to To-dos", category: "Navigation", key: "2"),
        KeyboardShortcut(id: "go.calendar", name: "Go to Calendar", category: "Navigation", key: "3"),
        KeyboardShortcut(id: "go.routines", name: "Go to Routines", category: "Navigation", key: "4"),

        // Search & Command Bar
        KeyboardShortcut(id: "search", name: "Search Mail", category: "Search & Commands", key: "f"),
        KeyboardShortcut(id: "commandBar", name: "Open Command Bar", category: "Search & Commands", key: "k"),
        KeyboardShortcut(id: "shortcutsHelp", name: "Show Shortcuts Help", category: "Search & Commands", key: "/"),

        // Mail actions
        KeyboardShortcut(id: "checkMail", name: "Check Mail", category: "Mail Actions", key: "r"),
        KeyboardShortcut(id: "refresh", name: "Full Refresh", category: "Mail Actions", key: "r", modifiers: [.command, .shift]),
        KeyboardShortcut(id: "compose", name: "New Email", category: "Mail Actions", key: "n"),
        KeyboardShortcut(id: "focus", name: "Start Focus Session", category: "Mail Actions", key: "f", modifiers: [.command, .shift]),
        KeyboardShortcut(id: "clearCompleted", name: "Clear Completed To-dos", category: "Mail Actions", key: "k", modifiers: [.command, .option]),
        KeyboardShortcut(id: "attachments", name: "Attachment Hub", category: "Mail Actions", key: "a", modifiers: [.command, .shift]),

        // Conversation actions (when reading — distinct from global Mail Actions & safe with text input)
        KeyboardShortcut(id: "reply", name: "Reply", category: "Conversation", key: "r", modifiers: [.control, .command]),
        KeyboardShortcut(id: "replyAll", name: "Reply All", category: "Conversation", key: "r", modifiers: [.control, .shift, .command]),
        KeyboardShortcut(id: "forward", name: "Forward", category: "Conversation", key: "f", modifiers: [.control, .command]),
        KeyboardShortcut(id: "archive", name: "Archive", category: "Conversation", key: "e", modifiers: [.command]),
        KeyboardShortcut(id: "delete", name: "Delete", category: "Conversation", key: "delete", modifiers: [.command]),
        KeyboardShortcut(id: "markUnread", name: "Mark Read/Unread", category: "Conversation", key: "u", modifiers: [.command]),
        KeyboardShortcut(id: "moveToInbox", name: "Move to Inbox", category: "Conversation", key: "i", modifiers: [.command]),
        KeyboardShortcut(id: "snooze", name: "Snooze / Remind", category: "Conversation", key: "r", modifiers: [.command, .option]),
        KeyboardShortcut(id: "mute", name: "Mute Conversation", category: "Conversation", key: "m", modifiers: [.command]),
        KeyboardShortcut(id: "print", name: "Print", category: "Conversation", key: "p", modifiers: [.command]),
    ]

    /// Shortcuts grouped by category for Settings UI.
    var byCategory: [(String, [KeyboardShortcut])] {
        Dictionary(grouping: all, by: \.category)
            .map { ($0.key, $0.value.sorted { $0.name < $1.name }) }
            .sorted { $0.0 < $1.0 }
    }

    // MARK: - Persistence

    private func load() {
        let dict = defaults.dictionary(forKey: prefix + "mappings") as? [String: [String: Any]] ?? [:]
        for (id, value) in dict {
            if let key = value["key"] as? String {
                customKeys[id] = key
            }
            if let modsRaw = value["modifiers"] as? [UInt] {
                customModifiers[id] = modsRaw.map { NSEvent.ModifierFlags(rawValue: $0) }
            }
        }
    }

    private func save() {
        var dict: [String: [String: Any]] = [:]
        for (id, key) in customKeys {
            dict[id] = ["key": key]
        }
        for (id, mods) in customModifiers {
            if dict[id] == nil { dict[id] = [:] }
            dict[id]!["modifiers"] = mods.map { $0.rawValue }
        }
        defaults.set(dict, forKey: prefix + "mappings")
    }

    // MARK: - Public API

    /// Get custom key for a shortcut ID.
    func customKey(for id: String) -> String? {
        customKeys[id]
    }

    /// Get custom modifiers for a shortcut ID.
    func customModifiers(for id: String) -> [NSEvent.ModifierFlags]? {
        customModifiers[id]
    }

    /// Get custom keyEquivalent (SwiftUI format).
    func customKeyEquivalent(for id: String) -> String? {
        customKeys[id]
    }

    /// Get custom keyEquivalentModifiers (SwiftUI format).
    func customKeyEquivalentModifiers(for id: String) -> EventModifiers? {
        guard let mods = customModifiers[id] else { return nil }
        var result: EventModifiers = []
        for m in mods {
            switch m {
            case .command: result.insert(.command)
            case .shift: result.insert(.shift)
            case .option: result.insert(.option)
            case .control: result.insert(.control)
            default: break
            }
        }
        return result.isEmpty ? nil : result
    }

    /// Set a custom mapping for a shortcut.
    func setCustom(_ shortcut: KeyboardShortcut, key: String, modifiers: [NSEvent.ModifierFlags]) {
        // Validate: must have at least one modifier
        guard !modifiers.isEmpty else { return }
        // Validate: key must be a single character or special key name
        guard key.count == 1 || ["delete", "escape", "return", "tab", "space"].contains(key.lowercased()) else { return }

        // Only save if different from default
        if key != shortcut.defaultKey || modifiers != shortcut.defaultModifiers {
            customKeys[shortcut.id] = key
            customModifiers[shortcut.id] = modifiers
        } else {
            // Reset to default
            customKeys.removeValue(forKey: shortcut.id)
            customModifiers.removeValue(forKey: shortcut.id)
        }
        save()
        objectWillChange.send()
    }

    /// Reset a shortcut to its default.
    func reset(_ shortcut: KeyboardShortcut) {
        customKeys.removeValue(forKey: shortcut.id)
        customModifiers.removeValue(forKey: shortcut.id)
        save()
        objectWillChange.send()
    }

    /// Reset all shortcuts to defaults.
    func resetAll() {
        customKeys.removeAll()
        customModifiers.removeAll()
        save()
        objectWillChange.send()
    }

    /// Check if a shortcut has a custom mapping.
    func isCustom(_ shortcut: KeyboardShortcut) -> Bool {
        customKeys[shortcut.id] != nil || customModifiers[shortcut.id] != nil
    }

    /// Safe lookup by shortcut ID.
    func shortcut(id: String) -> KeyboardShortcut? {
        all.first { $0.id == id }
    }
}

/// Helper: a key press recorder for the Settings UI.
struct KeyRecorder: View {
    let shortcut: KeyboardShortcut
    let store: KeyboardShortcutStore
    @State private var recording = false
    @State private var capturedKey = ""
    @State private var capturedModifiers: [NSEvent.ModifierFlags] = []
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let currentKey = shortcut.effectiveKey(using: store)
        let currentMods = shortcut.effectiveModifiers(using: store)

        Button(action: { startRecording() }) {
            HStack(spacing: 8) {
                if recording {
                    Text("Press keys…").foregroundStyle(.secondary).italic()
                    Image(systemName: "mic.fill").foregroundStyle(.red)
                        .symbolEffect(.pulse)
                } else {
                    Text(displayModifiers(currentMods) + currentKey.uppercased())
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(store.isCustom(shortcut) ? Color.accentColor : .primary)
                }
            }
            .frame(minWidth: 120, alignment: .trailing)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(recording ? Color.accentColor.opacity(0.1) : Color.clear)
                    .stroke(recording ? Color.accentColor : Color.clear, lineWidth: 2)
            )
        }
        .buttonStyle(.plain)
        .onKeyPress(phases: .down) { press in
            guard recording else { return .ignored }
            handleKeyPress(press)
            return .handled
        }
        .onExitCommand { if recording { cancelRecording() } }
    }

    private func startRecording() {
        recording = true
        capturedKey = ""
        capturedModifiers = []
    }

    private func cancelRecording() {
        recording = false
    }

    private func handleKeyPress(_ press: KeyPress) {
        let chars = press.characters
        let mods = press.modifiers

        // Must have at least one modifier (cmd, shift, option, control)
        let hasModifier = mods.contains(.command) || mods.contains(.shift) || mods.contains(.option) || mods.contains(.control)

        // Ignore pure modifier keys
        let isModifierOnly = chars.isEmpty || chars == "\u{1b}" // escape

        if hasModifier && !isModifierOnly {
            // Valid shortcut captured
            var modifierFlags: [NSEvent.ModifierFlags] = []
            if mods.contains(.command) { modifierFlags.append(.command) }
            if mods.contains(.shift) { modifierFlags.append(.shift) }
            if mods.contains(.option) { modifierFlags.append(.option) }
            if mods.contains(.control) { modifierFlags.append(.control) }

            // Get the actual key character
            let keyChar: String
            if chars == "\u{7f}" || chars == "\u{f728}" { // delete
                keyChar = "delete"
            } else if chars == "\u{1b}" { // escape
                keyChar = "escape"
            } else if chars == "\r" { // return
                keyChar = "return"
            } else if chars == "\t" { // tab
                keyChar = "tab"
            } else if chars == " " { // space
                keyChar = "space"
            } else {
                keyChar = chars.lowercased()
            }

            store.setCustom(shortcut, key: keyChar, modifiers: modifierFlags)
            recording = false
        }
        // If no modifier or just modifiers, keep recording
    }

    private func displayModifiers(_ mods: [NSEvent.ModifierFlags]) -> String {
        var s = ""
        if mods.contains(.control) { s += "⌃" }
        if mods.contains(.option) { s += "⌥" }
        if mods.contains(.shift) { s += "⇧" }
        if mods.contains(.command) { s += "⌘" }
        return s
    }
}

/// Reset button for a shortcut.
struct ResetShortcutButton: View {
    let shortcut: KeyboardShortcut
    let store: KeyboardShortcutStore

    var body: some View {
        if store.isCustom(shortcut) {
            Button("Reset") { store.reset(shortcut) }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Full keyboard shortcuts settings section.
struct KeyboardShortcutsSettings: View {
    @StateObject private var store = KeyboardShortcutStore.shared

    var body: some View {
        Form {
            Section {
                Text("Remap any ⌘+key shortcut. Click a shortcut to record a new one. Must include at least one modifier (⌘, ⇧, ⌥, ⌃).")
                    .font(.caption).foregroundStyle(.secondary)

                HStack {
                    Button("Reset All to Defaults") { store.resetAll() }
                        .buttonStyle(.bordered)
                    Spacer()
                }
            }

            ForEach(store.byCategory, id: \.0) { category, shortcuts in
                Section(category) {
                    ForEach(shortcuts) { shortcut in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(shortcut.name).font(.body)
                                Text(shortcut.id).font(.caption).foregroundStyle(.tertiary)
                            }
                            Spacer()
                            KeyRecorder(shortcut: shortcut, store: store)
                            ResetShortcutButton(shortcut: shortcut, store: store)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - View Integration

extension View {
    /// Converts a stored key name ("delete", "return", "space", "a", etc.) into a SwiftUI KeyEquivalent.
    private static func keyEquivalent(for keyStr: String) -> KeyEquivalent {
        switch keyStr.lowercased() {
        case "delete", "backspace": return .delete
        case "return", "enter": return .return
        case "escape", "esc": return .escape
        case "tab": return .tab
        case "space": return .space
        case "up": return .upArrow
        case "down": return .downArrow
        case "left": return .leftArrow
        case "right": return .rightArrow
        default: return KeyEquivalent(keyStr.first ?? " ")
        }
    }

    /// Applies a customizable keyboard shortcut from the store.
    @MainActor
    func keyboardShortcut(_ shortcut: KeyboardShortcut, store: KeyboardShortcutStore) -> some View {
        let keyStr = shortcut.currentKeyEquivalent(using: store)
        let keyEquiv = Self.keyEquivalent(for: keyStr)
        return self.keyboardShortcut(
            keyEquiv,
            modifiers: shortcut.currentKeyEquivalentModifiers(using: store)
        )
    }

    /// Safely applies a customizable keyboard shortcut by ID (no force-unwrap).
    @MainActor
    @ViewBuilder
    func customKeyboardShortcut(_ id: String, store: KeyboardShortcutStore) -> some View {
        if let s = store.shortcut(id: id) {
            self.keyboardShortcut(s, store: store)
        } else {
            self
        }
    }
}