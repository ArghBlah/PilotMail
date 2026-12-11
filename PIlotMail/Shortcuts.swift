import SwiftUI
import AppKit
import WebKit

// MARK: - Single-key shortcuts (7.9)
//
// One key, no ⌘, for the things you do to mail all day. They work in the conversation list (as before) and
// now while you're reading an email too, and the new ones write replies, move up and down, search and undo.
// Press ? for the whole list. Typing in any text box is never affected, and Settings → Keyboard turns them off.

/// What a key does.
enum MailKey: Equatable {
    case next, previous
    case complete, archive, setAside, remind, remindIn(Int), inbox, spam, delete, mute, undo
    case project, tags, folder, unread, newTodo
    case reply, replyAll, forward, compose
    case search, help

    /// Reads a key press. Letters with ⇧ write (⇧R reply, ⇧A reply all, ⇧F forward); everything else
    /// ignores ⇧, so Caps Lock can't turn R (remind) into a reply.
    static func from(_ characters: String, shift: Bool) -> MailKey? {
        switch characters {
        case " ": return .complete
        case "\u{7F}", "\u{F728}", "#": return .delete          // Delete, forward delete, #
        case "!": return .spam
        case "/": return .search
        case "?": return .help
        default: break
        }
        guard characters.count == 1 else { return nil }
        if let d = Int(characters), (1...9).contains(d) { return .remindIn(d) }
        let c = characters.lowercased()
        if shift {
            switch c {
            case "r": return .reply
            case "a": return .replyAll
            case "f": return .forward
            default: break
            }
        }
        switch c {
        case "j": return .next
        case "k": return .previous
        case "e": return .archive
        case "s": return .setAside
        case "r": return .remind
        case "i": return .inbox
        case "m": return .mute
        case "z": return .undo
        case "l": return .project
        case "t": return .tags
        case "f": return .folder
        case "u": return .unread
        case "n": return .newTodo
        case "c": return .compose
        default: return nil
        }
    }
}

struct MailKeyPress: Equatable {
    let key: MailKey
    let number: Int
}

@MainActor
@Observable
final class MailKeys {
    static let shared = MailKeys()
    static let onKey = "singleKeyShortcuts"

    var isOn: Bool = UserDefaults.standard.object(forKey: MailKeys.onKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(isOn, forKey: MailKeys.onKey) }
    }
    /// The ? sheet.
    var showSheet = false
    /// A key pressed while you were reading (the email has the keyboard then, not the list).
    private(set) var pressed: MailKeyPress?
    /// / : the window's search box listens for this.
    var searchRequest = 0
    /// J and K: the list scrolls to the conversation they move to.
    var scrollTarget: String?

    /// The main window, while the mail page is showing in it. Keys in other windows (writing, Settings) are left alone.
    @ObservationIgnored weak var mailWindow: NSWindow?
    @ObservationIgnored var mailOnScreen = false
    /// What the last tidy-up key moved out of the Inbox, so Z can bring it back.
    @ObservationIgnored var lastTidied: [Conversation] = []
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var count = 0

    private init() {}

    /// Starts listening for keys pressed while you read. Once is enough.
    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let used = MainActor.assumeIsolated { MailKeys.shared.handled(event) }
            return used ? nil : event
        }
    }

    /// The conversation list handles its own keys. This catches them when the email you're reading
    /// (or nothing at all) has the keyboard, and passes everything else straight through.
    private func handled(_ event: NSEvent) -> Bool {
        guard isOn, mailOnScreen, !AppModel.shared.commandBarOpen,
              let window = event.window, window === mailWindow, window.attachedSheet == nil,
              event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let chars = event.characters else { return false }
        let responder = window.firstResponder
        let reading = Self.isInWebView(responder)
        let nothing = responder == nil || responder === window
        guard reading || nothing else { return false }
        guard let key = MailKey.from(chars, shift: event.modifierFlags.contains(.shift)) else { return false }
        // While reading, Space scrolls the email, as you'd expect.
        if reading && key == .complete { return false }
        count += 1
        pressed = MailKeyPress(key: key, number: count)
        return true
    }

    private static func isInWebView(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let v = view {
            if v is WKWebView { return true }
            view = v.superview
        }
        return false
    }
}

/// Carries out a key on the selected conversations. Used by the list and by the page around it.
@MainActor
struct MailKeyActions {
    let model: AppModel
    let all: [Conversation]
    let selection: Binding<Set<String>>
    let sheet: Binding<ActionSheet?>
    let openWindow: OpenWindowAction

    /// Returns false when the key had nothing to act on.
    @discardableResult
    func perform(_ key: MailKey) -> Bool {
        let keys = MailKeys.shared
        // These work with nothing selected.
        switch key {
        case .compose:
            openWindow(value: ComposeDraft.new(from: model.includedAccounts.first?.email ?? model.accounts.first?.email ?? ""))
            return true
        case .search: keys.searchRequest += 1; return true
        case .help: keys.showSheet = true; return true
        case .undo: return undo()
        case .next: return move(1)
        case .previous: return move(-1)
        default: break
        }

        let chosen = all.filter { selection.wrappedValue.contains($0.id) }
        guard !chosen.isEmpty else { return false }
        let next = Self.nextSelection(after: chosen, in: all)
        let model = model
        func tidy(_ action: @escaping (Conversation) async -> Void) {
            keys.lastTidied = chosen
            selection.wrappedValue = next
            Task { for c in chosen { await action(c) } }
        }

        switch key {
        case .complete: tidy { await model.complete($0) }
        case .archive: tidy { await model.archive($0) }
        case .setAside: tidy { await model.setAside($0) }
        case .spam: tidy { await model.spam($0) }
        case .delete: tidy { await model.delete($0) }
        case .inbox: tidy { await model.moveToInbox($0) }
        case .remindIn(let days):
            let date = QuickTimes.morning(daysAhead: days)
            tidy { await model.remind($0, at: date) }
        case .mute:
            // One at a time, and it asks first: muting also hides every future reply.
            guard chosen.count == 1 else { NSSound.beep(); return false }
            MuteStore.shared.confirmMute(chosen[0], model: model)
        case .unread:
            let makeUnread = !chosen.allSatisfy(\.unread)
            Task { for c in chosen { await model.setUnread(c, makeUnread) } }
        case .remind: sheet.wrappedValue = .remind
        case .project: sheet.wrappedValue = .project
        case .tags: sheet.wrappedValue = .tags
        case .folder: sheet.wrappedValue = .folder
        case .newTodo:
            // The open conversation makes the to-do, the same as the New to-do button.
            guard chosen.count == 1 else { NSSound.beep(); return false }
            model.pendingNewTodo = chosen[0].id
        case .reply, .replyAll, .forward:
            guard chosen.count == 1 else { NSSound.beep(); return false }
            let c = chosen[0]
            let open = openWindow
            Task { await Self.write(key, about: c, model: model, openWindow: open) }
        default: return false
        }
        return true
    }

    /// ⇧R, ⇧A, ⇧F: a reply to (or forward of) the newest email in the conversation.
    private static func write(_ key: MailKey, about c: Conversation, model: AppModel, openWindow: OpenWindowAction) async {
        guard let m = await model.loadMessages(c).last else { NSSound.beep(); return }
        if key == .forward {
            let d = ComposeDraft.forward(m, me: m.account)
            if !m.attachments.isEmpty {
                let files = await model.outgoingAttachments(of: m)
                if !files.isEmpty { Outgoing.shared.returnedAttachments[d.id] = files }
            }
            openWindow(value: d)
        } else {
            openWindow(value: ComposeDraft.reply(to: m, all: key == .replyAll, me: m.account))
        }
    }

    /// J and K: one conversation down or up.
    private func move(_ by: Int) -> Bool {
        let ids = all.map(\.id)
        guard !ids.isEmpty else { return false }
        let picked = selection.wrappedValue
        let i: Int
        if by > 0 {
            i = ids.lastIndex { picked.contains($0) }.map { min($0 + 1, ids.count - 1) } ?? 0
        } else {
            i = ids.firstIndex { picked.contains($0) }.map { max($0 - 1, 0) } ?? 0
        }
        selection.wrappedValue = [ids[i]]
        MailKeys.shared.scrollTarget = ids[i]
        return true
    }

    /// Z: undoes the most recent action (archive, delete, set aside, snooze, etc.) via UndoHistory.
    private func undo() -> Bool {
        if !UndoHistory.shared.entries.isEmpty {
            Task { await UndoHistory.shared.undo() }
            return true
        }
        let keys = MailKeys.shared
        guard !keys.lastTidied.isEmpty else { NSSound.beep(); return true }
        let back = keys.lastTidied
        keys.lastTidied = []
        let model = model
        Task { for c in back { await model.moveToInbox(c, recordUndo: false) } }
        if back.count == 1 { selection.wrappedValue = [back[0].id] }
        return true
    }

    /// After acting on a conversation, select the next one so you can keep going.
    static func nextSelection(after chosen: [Conversation], in all: [Conversation]) -> Set<String> {
        guard let lastIndex = all.lastIndex(where: { c in chosen.contains { $0.id == c.id } }) else { return [] }
        let remaining = all.suffix(from: lastIndex + 1).first { c in !chosen.contains { $0.id == c.id } }
            ?? all.prefix(upTo: lastIndex).last { c in !chosen.contains { $0.id == c.id } }
        return remaining.map { [$0.id] } ?? []
    }
}

// MARK: - The ? sheet

struct MailKeysSheet: View {
    @Environment(\.dismiss) private var dismiss

    static let groups: [(title: String, keys: [(String, String)])] = [
        ("Getting around", [
            ("J  ·  K", "Next · previous conversation"),
            ("↓  ·  ↑", "The same, in the list"),
            ("/", "Search"),
            ("C", "New email"),
            ("?", "This list")
        ]),
        ("Writing", [
            ("⇧R", "Reply"),
            ("⇧A", "Reply all"),
            ("⇧F", "Forward"),
            ("N", "New to-do from this email")
        ]),
        ("Out of the Inbox", [
            ("Space", "Complete (in the list)"),
            ("E", "Archive"),
            ("S", "Set aside"),
            ("R", "Remind me… (pick a time)"),
            ("1 – 9", "Remind me in that many days"),
            ("!", "Spam"),
            ("⌫  or  #", "Delete"),
            ("M", "Mute (asks first)"),
            ("Z", "Undo the last of these: back to the Inbox")
        ]),
        ("Sorting", [
            ("I", "Back to the Inbox"),
            ("U", "Read · unread"),
            ("L", "Add to a project"),
            ("T", "Tags"),
            ("F", "Move to a folder")
        ])
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Keyboard shortcuts").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text("One key, no ⌘. They work in the conversation list and while you're reading an email, never while you're typing in a box.")
                .font(.callout).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 28) {
                VStack(alignment: .leading, spacing: 14) {
                    group(Self.groups[0])
                    group(Self.groups[1])
                }
                VStack(alignment: .leading, spacing: 14) {
                    group(Self.groups[2])
                    group(Self.groups[3])
                }
            }
            Text("Turn them off in Settings → Keyboard. ⌘/ opens this list from any page.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 640)
    }

    private func group(_ g: (title: String, keys: [(String, String)])) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(g.title).font(.headline)
            ForEach(g.keys, id: \.0) { k in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(k.0)
                        .font(.body.monospaced().weight(.semibold))
                        .frame(width: 84, alignment: .leading)
                    Text(k.1).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Settings → Keyboard

struct KeyboardSettings: View {
    @Bindable var keys = MailKeys.shared

    var body: some View {
        Form {
            Section {
                Toggle("Single-key shortcuts", isOn: $keys.isOn)
                Text("E to archive, ⇧R to reply, J and K to move, and the rest below. Turn this off if you keep pressing them by accident. The ⌘ shortcuts, and Space and Delete in the conversation list, still work.")
                    .font(.caption).foregroundStyle(.secondary)
                Text("In the main window, press ? (or ⌘/) for this list as a sheet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(MailKeysSheet.groups, id: \.title) { g in
                Section(g.title) {
                    ForEach(g.keys, id: \.0) { k in
                        LabeledContent {
                            Text(k.1).foregroundStyle(.secondary)
                        } label: {
                            Text(k.0).font(.body.monospaced())
                        }
                    }
                }
            }

            // ⌘+Key shortcuts customization
            Section("⌘+Key Shortcuts") {
                NavigationLink("Customize ⌘+Key Shortcuts…") {
                    KeyboardShortcutsSettings()
                        .navigationTitle("⌘+Key Shortcuts")
                }
                Text("Remap shortcuts like ⌘K (Command Bar), ⌘1–4 (tabs), ⌘N (new email), and more.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
