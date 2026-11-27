import SwiftUI

// MARK: - Swipe actions on conversations
//
// Two-finger swipe on a conversation in the list, like Apple Mail, Spark and Airmail:
//  • Swipe right (from the left edge) to reveal up to four buttons. A long, full swipe does the outermost one.
//  • Swipe left (from the right edge) for the other side's buttons, delete by default.
// Every slot can be changed in Settings → Swipes, with presets that copy other mail apps.

enum SwipeAction: String, CaseIterable, Identifiable, Codable {
    case complete, archive, delete, spam, toggleRead, setAside, remind, remindTomorrow,
         moveToFolder, moveToInbox, project, tags, trackReply, vipSender, calmView, makeTodo

    var id: String { rawValue }

    var title: String {
        switch self {
        case .complete: return "Complete"
        case .archive: return "Archive"
        case .delete: return "Delete"
        case .spam: return "Spam"
        case .toggleRead: return "Read / Unread"
        case .setAside: return "Set Aside"
        case .remind: return "Remind…"
        case .remindTomorrow: return "Tomorrow"
        case .moveToFolder: return "Move…"
        case .moveToInbox: return "To Inbox"
        case .project: return "Project…"
        case .tags: return "Tags…"
        case .trackReply: return "Wait for Reply"
        case .vipSender: return "VIP"
        case .calmView: return "Calm View"
        case .makeTodo: return "To-do"
        }
    }

    /// What it does, for Settings.
    var explanation: String {
        switch self {
        case .complete: return "Mark the conversation done"
        case .archive: return "Out of the Inbox, kept in All Mail"
        case .delete: return "Move to Deleted Items"
        case .spam: return "Report as spam"
        case .toggleRead: return "Mark read, or unread"
        case .setAside: return "Park it until you're ready"
        case .remind: return "Pick when it comes back"
        case .remindTomorrow: return "Back tomorrow at 9 AM"
        case .moveToFolder: return "Pick a folder or label"
        case .moveToInbox: return "Back to the Inbox"
        case .project: return "Add to a project"
        case .tags: return "Tag it"
        case .trackReply: return "Track it under Waiting On"
        case .vipSender: return "Make the sender a VIP"
        case .calmView: return "Open it in calm view"
        case .makeTodo: return "Turn it into a to-do"
        }
    }

    var icon: String {
        switch self {
        case .complete: return "checkmark.circle"
        case .archive: return "archivebox"
        case .delete: return "trash"
        case .spam: return "xmark.octagon"
        case .toggleRead: return "envelope.badge"
        case .setAside: return "rectangle.stack"      // (8.0.1)
        case .remind: return "clock"
        case .remindTomorrow: return "sunrise"
        case .moveToFolder: return "folder"
        case .moveToInbox: return "tray"
        case .project: return "square.stack.3d.up"
        case .tags: return "tag"
        case .trackReply: return "hourglass"
        case .vipSender: return "star"
        case .calmView: return "leaf"
        case .makeTodo: return "checklist"
        }
    }

    var tint: Color {
        switch self {
        case .complete: return .green
        case .archive: return .indigo
        case .delete: return .red
        case .spam: return .brown
        case .toggleRead: return .blue
        case .setAside: return .teal
        case .remind, .remindTomorrow: return .orange
        case .moveToFolder, .moveToInbox: return .purple
        case .project, .tags: return .pink
        case .trackReply: return .cyan
        case .vipSender: return .yellow
        case .calmView: return .mint
        case .makeTodo: return .gray
        }
    }

    /// Takes the conversation out of the list, so it's worth confirming before a full swipe does it.
    var isDestructive: Bool { self == .delete || self == .spam }
}

/// What's on each side. The first action on a side is the outermost button, and the one a full swipe does.
@MainActor @Observable
final class SwipeSettings {
    static let shared = SwipeSettings()
    private let d = UserDefaults.standard
    static let maxPerSide = 4

    var enabled: Bool { didSet { d.set(enabled, forKey: "swipeEnabled") } }
    var right: [SwipeAction] { didSet { save(right, "swipeRight") } }       // swipe right: buttons on the left edge
    var left: [SwipeAction] { didSet { save(left, "swipeLeft") } }          // swipe left: buttons on the right edge
    var fullRight: Bool { didSet { d.set(fullRight, forKey: "swipeFullRight") } }
    var fullLeft: Bool { didSet { d.set(fullLeft, forKey: "swipeFullLeft") } }

    struct Preset: Identifiable {
        let name: String
        let note: String
        let right: [SwipeAction]
        let left: [SwipeAction]
        var id: String { name }
    }

    static let presets: [Preset] = [
        Preset(name: "Pilot Mail", note: "Right: archive, set aside, remind, move. Left: delete, unread, spam.",
               right: [.archive, .setAside, .remind, .moveToFolder], left: [.delete, .toggleRead, .spam]),
        Preset(name: "To-do first (Mail Pilot)", note: "Right: complete, remind tomorrow, set aside, remind… Left: delete, archive.",
               right: [.complete, .remindTomorrow, .setAside, .remind], left: [.delete, .archive]),
        Preset(name: "Apple Mail", note: "Right: unread. Left: delete, move, remind.",
               right: [.toggleRead], left: [.delete, .moveToFolder, .remind]),
        Preset(name: "Gmail", note: "Right: archive. Left: delete.",
               right: [.archive], left: [.delete]),
        Preset(name: "Spark / Airmail", note: "Right: set aside, remind. Left: archive, delete.",
               right: [.setAside, .remind], left: [.archive, .delete])
    ]

    private init() {
        let d = UserDefaults.standard
        enabled = d.object(forKey: "swipeEnabled") as? Bool ?? true
        right = Self.load("swipeRight") ?? Self.presets[0].right
        left = Self.load("swipeLeft") ?? Self.presets[0].left
        fullRight = d.object(forKey: "swipeFullRight") as? Bool ?? true
        fullLeft = d.object(forKey: "swipeFullLeft") as? Bool ?? true
    }

    func apply(_ p: Preset) { right = p.right; left = p.left }

    private func save(_ list: [SwipeAction], _ key: String) { d.set(list.map(\.rawValue), forKey: key) }
    private static func load(_ key: String) -> [SwipeAction]? {
        guard let raw = UserDefaults.standard.stringArray(forKey: key) else { return nil }
        return raw.compactMap(SwipeAction.init(rawValue:))
    }
}

// MARK: - On a conversation row

/// Adds the swipe buttons to a conversation in the list. Buttons that need a choice (Remind…, Move…)
/// select the conversation and open the same picker as the keyboard shortcut.
struct ConversationSwipes: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let conversation: Conversation
    @Binding var selection: Set<String>
    @Binding var sheet: ActionSheet?
    @State private var settings = SwipeSettings.shared
    @State private var calmOpen = false

    func body(content: Content) -> some View {
        if settings.enabled {
            content
                .swipeActions(edge: .leading, allowsFullSwipe: settings.fullRight) {
                    ForEach(settings.right) { button($0) }
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: settings.fullLeft) {
                    ForEach(settings.left) { button($0) }
                }
                .sheet(isPresented: $calmOpen) {
                    CalmReadView(conversation: conversation,
                                 messages: model.messageCache[conversation.id] ?? MessageCache.load(conversation.id) ?? [])
                }
        } else {
            content
        }
    }

    private func button(_ a: SwipeAction) -> some View {
        Button(role: a.isDestructive ? .destructive : nil) { run(a) } label: {
            Label(label(a), systemImage: icon(a))
        }
        .tint(a.tint)
    }

    /// Read / Unread and VIP show what they'll do for this conversation.
    private func label(_ a: SwipeAction) -> String {
        switch a {
        case .toggleRead: return conversation.unread ? "Read" : "Unread"
        case .vipSender: return isVIP ? "Not VIP" : "VIP"
        case .trackReply: return CalmMail.shared.waiting[conversation.id] == nil ? "Wait" : "Stop Waiting"
        default: return a.title.replacingOccurrences(of: "…", with: "")
        }
    }

    private func icon(_ a: SwipeAction) -> String {
        switch a {
        case .toggleRead: return conversation.unread ? "envelope.open" : "envelope.badge"
        case .vipSender: return isVIP ? "star.slash" : "star"
        default: return a.icon
        }
    }

    private var sender: String { conversation.threads.map(\.fromAddress).first { !$0.isEmpty } ?? "" }
    private var isVIP: Bool { CalmMail.shared.isVIPSender(sender) }

    private func later(_ next: @escaping @MainActor () -> Void) {
        Task { @MainActor in try? await Task.sleep(for: .milliseconds(120)); next() }
    }

    private func run(_ a: SwipeAction) {
        let c = conversation
        switch a {
        case .complete: Task { await model.complete(c) }
        case .archive: Task { await model.archive(c) }
        case .delete: Task { await model.delete(c) }
        case .spam: Task { await model.spam(c) }
        case .toggleRead: Task { await model.setUnread(c, !c.unread) }
        case .setAside: Task { await model.setAside(c) }
        case .remindTomorrow: Task { await model.remind(c, at: QuickTimes.morning(daysAhead: 1)) }
        case .moveToInbox: Task { await model.moveToInbox(c) }
        // Open the conversation first, then its window a moment later (both at once could freeze SwiftUI).
        case .remind: selection = [c.id]; later { sheet = .remind }
        case .moveToFolder: selection = [c.id]; later { sheet = .folder }
        case .project: selection = [c.id]; later { sheet = .project }
        case .tags: selection = [c.id]; later { sheet = .tags }
        case .trackReply:
            if CalmMail.shared.waiting[c.id] == nil { CalmMail.shared.track(c) } else { CalmMail.shared.stopWaiting(c.id) }
        case .vipSender: CalmMail.shared.toggleVIPSender(sender)
        case .calmView: calmOpen = true
        case .makeTodo:
            // Opens the conversation with the new to-do window, like pressing the to-do button in it.
            selection = [c.id]
            model.pendingNewTodo = c.id
        }
    }
}

extension View {
    func conversationSwipes(_ c: Conversation, selection: Binding<Set<String>>, sheet: Binding<ActionSheet?>) -> some View {
        modifier(ConversationSwipes(conversation: c, selection: selection, sheet: sheet))
    }
}

// MARK: - Settings → Swipes

struct SwipeSettingsView: View {
    @State private var s = SwipeSettings.shared

    var body: some View {
        @Bindable var s = s
        Form {
            Section {
                Toggle("Swipe on conversations", isOn: $s.enabled)
                Text("Swipe with two fingers on the trackpad (or a Magic Mouse) across a conversation in the list. A short swipe shows the buttons; a long swipe all the way across does the outermost one.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if s.enabled {
                Section("Preview") {
                    SwipePreview(right: s.right, left: s.left)
                }
                Section {
                    sideEditor(actions: $s.right, other: s.left, edge: "left")
                    Toggle("Long swipe does “\(s.right.first?.title ?? "the first")”", isOn: $s.fullRight)
                        .disabled(s.right.isEmpty)
                } header: {
                    Label("Swipe right →  (buttons appear on the left)", systemImage: "hand.point.right")
                }
                Section {
                    sideEditor(actions: $s.left, other: s.right, edge: "right")
                    Toggle("Long swipe does “\(s.left.first?.title ?? "the first")”", isOn: $s.fullLeft)
                        .disabled(s.left.isEmpty)
                } header: {
                    Label("←  Swipe left  (buttons appear on the right)", systemImage: "hand.point.left")
                }
                Section("Start from a preset") {
                    ForEach(SwipeSettings.presets) { p in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(p.name)
                                Text(p.note).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Use") { s.apply(p) }.controlSize(.small)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    /// Up to four slots. Slot 1 is the outermost button (and the long swipe).
    private func sideEditor(actions: Binding<[SwipeAction]>, other: [SwipeAction], edge: String) -> some View {
        let list = actions.wrappedValue
        return VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(list.enumerated()), id: \.offset) { i, a in
                HStack(spacing: 8) {
                    Text(i == 0 ? "1 · outermost" : "\(i + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        .frame(width: 80, alignment: .leading)
                    Picker("", selection: Binding(get: { a }, set: { actions.wrappedValue[i] = $0 })) {
                        ForEach(SwipeAction.allCases) { opt in
                            Label("\(opt.title) · \(opt.explanation)", systemImage: opt.icon).tag(opt)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 320)
                    if other.contains(a) {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                            .help("This is on the other side too. That's allowed, just checking.")
                    }
                    Spacer()
                    Button { if i > 0 { actions.wrappedValue.swapAt(i, i - 1) } } label: { Image(systemName: "arrow.up") }
                        .buttonStyle(.borderless).disabled(i == 0).help("Move toward the \(edge) edge")
                    Button { if i < list.count - 1 { actions.wrappedValue.swapAt(i, i + 1) } } label: { Image(systemName: "arrow.down") }
                        .buttonStyle(.borderless).disabled(i == list.count - 1).help("Move inward")
                    Button { actions.wrappedValue.remove(at: i) } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).help("Remove this button")
                }
            }
            if list.count < SwipeSettings.maxPerSide {
                Menu {
                    ForEach(SwipeAction.allCases.filter { !list.contains($0) }) { opt in
                        Button { actions.wrappedValue.append(opt) } label: { Label(opt.title, systemImage: opt.icon) }
                    }
                } label: { Label(list.isEmpty ? "Add a button" : "Add another button", systemImage: "plus") }
                    .fixedSize()
            }
            if list.isEmpty {
                Text("Nothing on this side, so swiping this way does nothing.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// A pretend conversation showing both sides' buttons, as they'll appear.
private struct SwipePreview: View {
    let right: [SwipeAction]
    let left: [SwipeAction]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            row(buttons: right, leading: true)
            row(buttons: left, leading: false)
        }
    }

    private func row(buttons: [SwipeAction], leading: Bool) -> some View {
        HStack(spacing: 0) {
            if leading { strip(buttons) }
            VStack(alignment: .leading, spacing: 2) {
                Text("Sam Lee").font(.callout.bold())
                Text("Quick question about Thursday").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor))
            if !leading { strip(buttons.reversed()) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary))
        .overlay(alignment: leading ? .topTrailing : .topLeading) {
            Text(leading ? "swipe right →" : "← swipe left").font(.caption2).foregroundStyle(.tertiary).padding(4)
        }
    }

    private func strip(_ list: [SwipeAction]) -> some View {
        HStack(spacing: 0) {
            ForEach(list) { a in
                VStack(spacing: 2) {
                    Image(systemName: a.icon)
                    Text(a.title.replacingOccurrences(of: "…", with: "")).font(.caption2).lineLimit(1)      // (8.0) a standard size, not 9-point
                }
                .foregroundStyle(.white)
                .frame(width: 62, height: 44)
                .background(a.tint)
            }
        }
    }
}
