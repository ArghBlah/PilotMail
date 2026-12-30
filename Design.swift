import SwiftUI
import AppKit

// MARK: - The look (4.0)
//
// "Modern": Liquid Glass on floating pieces, animated symbols, rolling numbers, gentle motion.
// "Original": exactly how Pilot Mail looked before 4.0 (Settings → Appearance → Look). (Stored as "classicLook".)
// Everything new in 4.0 goes through the helpers below, so switching to Classic really brings the old UI back.
// Motion also switches off with Reduce Motion (System Settings → Accessibility → Display).

enum PilotLook {
    static let key = "classicLook"
    static var modern: Bool { !UserDefaults.standard.bool(forKey: key) }
    /// Quick and springy: never long enough to feel like waiting.
    static let motion = Animation.snappy(duration: 0.28)
    /// The animation to use for something you just did, or nil for Classic / Reduce Motion.
    static func animation(reduceMotion: Bool) -> Animation? {
        modern && !reduceMotion ? motion : nil
    }
}

/// Runs a change with the app's motion (Modern) or instantly (Classic / Reduce Motion).
@MainActor func withPilotAnimation(_ change: () -> Void) {
    let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    withAnimation(PilotLook.animation(reduceMotion: reduce), change)
}

extension View {
    /// Animates changes to `value` with the app's motion (none in Classic or with Reduce Motion).
    func pilotAnimation<V: Equatable>(_ value: V) -> some View { modifier(PilotAnimated(value: value)) }
    /// A number that rolls to its new value instead of jumping.
    func pilotRollingNumber<V: Equatable>(_ value: V) -> some View { modifier(RollingNumber(value: value)) }
    /// A small bounce of the symbol when `trigger` changes (ticking a to-do, a reminder coming back…).
    func pilotBounce<V: Equatable>(_ trigger: V) -> some View { modifier(SymbolBounce(trigger: trigger)) }
    /// A gentle "working on it" breathing of the symbol while `active`.
    func pilotBusy(_ active: Bool) -> some View { modifier(SymbolBusy(active: active)) }
    /// A light tap on the trackpad when `trigger` changes (Force Touch trackpads only).
    func pilotFeedback<V: Equatable>(_ trigger: V) -> some View { modifier(TrackpadTap(trigger: trigger)) }
    /// Something floating above the content: Liquid Glass (Modern), or the old frosted card (Classic).
    func pilotFloating<S: InsettableShape>(in shape: S) -> some View { modifier(Floating(shape: shape)) }
    /// Custom pieces fade back when the window isn't in front, like the system's own controls.
    func pilotDimWhenInactive() -> some View { modifier(DimWhenInactive()) }
    /// Glass buttons (Modern) or the usual ones (Classic).
    /// (Use this instead of .buttonStyle: the style closest to a button wins, so both can't be set.)
    func pilotGlassButtons(prominent: Bool = false, classic: ClassicButtons = .unchanged) -> some View {
        modifier(GlassButtons(prominent: prominent, classicStyle: classic))
    }
}

private struct PilotAnimated<V: Equatable>: ViewModifier {
    let value: V
    @AppStorage(PilotLook.key) private var classic = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        content.animation(classic || reduceMotion ? nil : PilotLook.motion, value: value)
    }
}

private struct RollingNumber<V: Equatable>: ViewModifier {
    let value: V
    @AppStorage(PilotLook.key) private var classic = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if classic || reduceMotion {
            content
        } else {
            content.contentTransition(.numericText()).animation(PilotLook.motion, value: value)
        }
    }
}

private struct SymbolBounce<V: Equatable>: ViewModifier {
    let trigger: V
    @AppStorage(PilotLook.key) private var classic = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if classic || reduceMotion { content } else { content.symbolEffect(.bounce, value: trigger) }
    }
}

private struct SymbolBusy: ViewModifier {
    let active: Bool
    @AppStorage(PilotLook.key) private var classic = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    func body(content: Content) -> some View {
        if classic || reduceMotion { content } else { content.symbolEffect(.breathe, isActive: active) }
    }
}

private struct TrackpadTap<V: Equatable>: ViewModifier {
    let trigger: V
    @AppStorage(PilotLook.key) private var classic = false
    func body(content: Content) -> some View {
        if classic { content } else { content.sensoryFeedback(.alignment, trigger: trigger) }
    }
}

/// A tap only when the value becomes something (e.g. a dragged to-do moving over a new day), not when it clears.
private struct TrackpadTapWhenSet<V: Equatable>: ViewModifier {
    let value: V?
    @AppStorage(PilotLook.key) private var classic = false
    func body(content: Content) -> some View {
        if classic { content } else { content.sensoryFeedback(.alignment, trigger: value) { _, new in new != nil } }
    }
}

extension View {
    func pilotFeedbackWhenSet<V: Equatable>(_ value: V?) -> some View { modifier(TrackpadTapWhenSet(value: value)) }
}

private struct Floating<S: InsettableShape>: ViewModifier {
    let shape: S
    @AppStorage(PilotLook.key) private var classic = false
    func body(content: Content) -> some View {
        if classic {
            content
                .background(.regularMaterial, in: shape)
                .overlay(shape.strokeBorder(.separator))
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
        } else {
            content.glassEffect(.regular, in: shape)
        }
    }
}

private struct DimWhenInactive: ViewModifier {
    @AppStorage(PilotLook.key) private var classic = false
    @Environment(\.appearsActive) private var appearsActive
    func body(content: Content) -> some View {
        content
            .saturation(classic || appearsActive ? 1 : 0.35)
            .opacity(classic || appearsActive ? 1 : 0.8)
    }
}

/// What buttons look like in Classic, when Modern makes them glass.
enum ClassicButtons { case unchanged, bordered, borderedProminent }

private struct GlassButtons: ViewModifier {
    let prominent: Bool
    let classicStyle: ClassicButtons
    @AppStorage(PilotLook.key) private var classic = false
    func body(content: Content) -> some View {
        if classic {
            switch classicStyle {
            case .unchanged: content
            case .bordered: content.buttonStyle(.bordered)
            case .borderedProminent: content.buttonStyle(.borderedProminent)
            }
        } else if prominent {
            content.buttonStyle(.glassProminent)
        } else {
            content.buttonStyle(.glass)
        }
    }
}

// MARK: - Hover actions on mail rows

/// Point at a conversation and its most-used actions appear at the end of the row (Modern only):
/// Complete, Set Aside, Snooze… and To-do. The list stays clean; the actions are one click away.
struct RowHoverActions: ViewModifier {
    @Environment(AppModel.self) private var model
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(PilotLook.key) private var classic = false
    let conversation: Conversation
    @Binding var selection: Set<String>
    @Binding var sheet: ActionSheet?
    @State private var shown = false

    func body(content: Content) -> some View {
        if classic {
            content
        } else {
            content
                .overlay(alignment: .trailing) {
                    if shown {
                        HStack(spacing: 2) {
                            HoverIconButton(title: "Complete", icon: "checkmark", tint: .green) {
                                Task { await model.complete(conversation) }
                            }
                            HoverIconButton(title: "Set Aside", icon: "rectangle.stack", tint: .orange) {
                                Task { await model.setAside(conversation) }
                            }
                            HoverIconButton(title: "Snooze…", icon: "moon.zzz", tint: .indigo) {
                                openThen { sheet = .snooze }
                            }
                            HoverIconButton(title: "Make a to-do", icon: "checklist", tint: .purple) {
                                openThen { model.pendingNewTodo = conversation.id }
                            }
                        }
                        .padding(.horizontal, 4).padding(.vertical, 3)
                        .background(.regularMaterial, in: Capsule())
                        .overlay(Capsule().strokeBorder(.separator, lineWidth: 0.5))
                        .shadow(color: .black.opacity(0.14), radius: 4, y: 1)
                        .fixedSize()
                        .padding(.trailing, 6)
                        .transition(.opacity)
                    }
                }
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: shown)
                .onHover { inside in
                    if shown != inside { shown = inside }
                }
        }
    }

    /// Puts the buttons away, opens the conversation, and only then shows the window that goes with it.
    /// Doing all three in one go could send SwiftUI into an update loop (the 4.1 freeze).
    private func openThen(_ next: @escaping @MainActor () -> Void) {
        shown = false
        Task { @MainActor in
            await Task.yield()
            selection = [conversation.id]
            try? await Task.sleep(for: .milliseconds(120))   // let the conversation open first
            next()
        }
    }
}

private struct HoverIconButton: View {
    let title: String
    let icon: String
    let tint: Color
    let run: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: run) {
            Image(systemName: icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hovering ? tint : .secondary)
                .frame(width: 26, height: 24)
                .background(hovering ? tint.opacity(0.14) : Color.clear, in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}

// MARK: - Quiet hover-tinted action button & Liquid Glass pulse pill

/// Borderless, calm toolbar/header button that reveals a soft tinted glass/pill wash on hover.
struct PilotQuietActionButton: View {
    let title: String
    let icon: String
    var tint: Color = .accentColor
    var showLabel: Bool = true
    var role: ButtonRole? = nil
    let action: () -> Void
    @State private var hovering = false
    @AppStorage(PilotLook.key) private var classic = false

    var body: some View {
        Button(role: role, action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .medium))
                if showLabel {
                    Text(title)
                        .font(.callout)
                        .lineLimit(1)
                }
            }
            .foregroundStyle(hovering ? (role == .destructive ? Color.red : tint) : Color.primary.opacity(0.82))
            .padding(.horizontal, showLabel ? 9 : 7)
            .padding(.vertical, 5)
            .background(
                hovering
                    ? (role == .destructive ? Color.red.opacity(0.12) : tint.opacity(0.12))
                    : (classic ? Color.primary.opacity(0.05) : Color.clear),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel(title)
    }
}

/// Compact Liquid Glass pill used in the To-do Dashboard's Today Pulse rail.
struct PilotPulsePill: View {
    let icon: String
    let text: String
    var tint: Color = .secondary
    var active: Bool = false
    @AppStorage(PilotLook.key) private var classic = false

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(active ? tint : tint.opacity(0.9))
            Text(text)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background {
            if classic {
                Capsule()
                    .fill(active ? tint.opacity(0.16) : Color.primary.opacity(0.06))
                    .overlay(Capsule().strokeBorder(active ? tint.opacity(0.35) : Color.primary.opacity(0.10)))
            } else {
                Capsule()
                    .fill(active ? tint.opacity(0.14) : Color.clear)
                    .glassEffect(.regular, in: Capsule())
            }
        }
        .contentShape(Capsule())
    }
}

extension View {
    func rowHoverActions(_ c: Conversation, selection: Binding<Set<String>>, sheet: Binding<ActionSheet?>) -> some View {
        modifier(RowHoverActions(conversation: c, selection: selection, sheet: sheet))
    }
}

// MARK: - While the very first mail loads

/// Grey shapes where conversations will appear (Modern), instead of an empty list, on a first launch
/// before anything has been saved. Feels faster than a spinner, and the real rows drop into place.
struct LoadingRows: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false
    var body: some View {
        List {
            ForEach(0..<9, id: \.self) { i in
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 2).fill(.quaternary).frame(width: 4, height: 34)
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            RoundedRectangle(cornerRadius: 3).fill(.quaternary).frame(width: [140, 110, 170][i % 3], height: 11)
                            Spacer()
                            RoundedRectangle(cornerRadius: 3).fill(.quaternary).frame(width: 44, height: 9)
                        }
                        RoundedRectangle(cornerRadius: 3).fill(.quaternary).frame(width: [220, 180, 250][i % 3], height: 10)
                        RoundedRectangle(cornerRadius: 3).fill(.quinary).frame(maxWidth: .infinity).frame(height: 9)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .listStyle(.inset)
        .opacity(dim ? 0.55 : 1)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dim = true }
        }
        .accessibilityLabel("Loading mail")
    }
}

// MARK: - Inbox zero

/// A small, calm reward for an empty inbox (Modern): one bounce, and what you got done today.
struct InboxZeroView: View {
    @Environment(AppModel.self) private var model
    @State private var focus = PilotFocus.shared
    @State private var appeared = 0

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(RadialGradient(colors: [Color.accentColor.opacity(0.28), .clear], center: .center, startRadius: 4, endRadius: 70))
                    .frame(width: 140, height: 140)
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 52))
                    .foregroundStyle(Color.accentColor.gradient)
                    .pilotBounce(appeared)
            }
            Text("Inbox zero").font(.title2.bold())
            Text("Nicely done.").foregroundStyle(.secondary)
            let done = model.doneToday.count
            if done > 0 || focus.focusedToday > 60 {
                HStack(spacing: 14) {
                    Label("\(done) done today", systemImage: "checkmark.circle")
                    if focus.focusedToday > 60 { Label("\(duration(focus.focusedToday)) focused", systemImage: "scope") }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.vertical, 7)
                .glassEffect(.regular, in: Capsule())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { appeared += 1 }
    }
}

// MARK: - Switching between Mail, To-dos, Calendar and Routines

/// Classic: the old segmented control. Modern: icons with a highlight that slides to the one you pick.
struct AreaSwitcher: View {
    @Binding var area: AppMode
    @AppStorage(PilotLook.key) private var classic = false
    @Namespace private var space

    /// (8.0) Routines can be hidden in Settings → Features.
    private var areas: [(AppMode, String, String)] {
        let all: [(AppMode, String, String)] = [
            (.mail, "Mail", "tray.2"), (.todos, "To-dos", "checklist"),
            (.calendar, "Calendar", "calendar"), (.routines, "Routines", "repeat.circle")
        ]
        return all.filter { $0.0 != .routines || Features.shared.isShown(.routines) }
    }

    var body: some View {
        if classic {
            Picker("Area", selection: $area) {
                ForEach(areas, id: \.0) { a in Label(a.1, systemImage: a.2).tag(a.0) }
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
        } else {
            HStack(spacing: 2) {
                ForEach(areas, id: \.0) { a in
                    let on = area == a.0
                    Button { withPilotAnimation { area = a.0 } } label: {
                        Image(systemName: a.2)
                            .frame(width: 30, height: 22)
                            .foregroundStyle(on ? Color.white : Color.primary)
                            .background {
                                if on {
                                    Capsule().fill(Color.accentColor.gradient)
                                        .matchedGeometryEffect(id: "selectedArea", in: space)
                                }
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(a.1)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            .padding(2)
            .fixedSize()
            .pilotDimWhenInactive()
        }
    }
}

// MARK: - Segmented choice drawn in SwiftUI (4.8.3)

/// Looks like a segmented picker, but is made of plain SwiftUI buttons. Use it inside list rows:
/// the system segmented control updates its accessibility details while SwiftUI is still updating the row,
/// and inside a list that can loop forever (the Block time / Save freeze).
struct PilotSegments<Value: Hashable>: View {
    @Binding var selection: Value
    let options: [(Value, String)]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                let (value, title) = options[i]
                let on = value == selection
                Button { selection = value } label: {
                    Text(title)
                        .font(.callout)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .frame(minWidth: 44)
                        .foregroundStyle(on ? Color.white : Color.primary)
                        .background(on ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: 5))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(2)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Tooltips that always show (5.3)

extension View {
    /// A tooltip that shows reliably. SwiftUI's own `.help` sometimes doesn't appear for glass buttons inside a
    /// scrolling email, so the words are also set the AppKit way. VoiceOver reads them too.
    func pilotTip(_ text: String) -> some View {
        self.help(text)
            .overlay(TooltipArea(text: text))
            .accessibilityHint(text)
    }
}

private struct TooltipArea: NSViewRepresentable {
    let text: String
    func makeNSView(context: Context) -> TipView {
        let v = TipView()
        v.toolTip = text
        return v
    }
    func updateNSView(_ v: TipView, context: Context) {
        if v.toolTip != text { v.toolTip = text }
    }
}

/// Shows the tooltip, but lets every click go through to the button underneath.
final class TipView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
