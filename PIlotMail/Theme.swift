import SwiftUI
import AppKit

/// Light / Dark / follow the system.
enum Appearance: String, CaseIterable, Identifiable {
    case system = "Match system", light = "Light", dark = "Dark"
    var id: String { rawValue }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// Preset color schemes. Each works in both light and dark mode:
/// the accent colors buttons and highlights, and the wash gently tints the backgrounds.
enum AppTheme: String, CaseIterable, Identifiable {
    case classic = "Classic", ocean = "Ocean", forest = "Forest", sunset = "Sunset",
         lavender = "Lavender", rose = "Rose", graphite = "Graphite", sand = "Sand", highContrast = "High contrast"
    var id: String { rawValue }

    var accent: Color {
        switch self {
        case .classic: return .accentColor
        case .ocean: return Color(hex: "#1F7FB8")
        case .forest: return Color(hex: "#2F8A4E")
        case .sunset: return Color(hex: "#E2623B")
        case .lavender: return Color(hex: "#7A5CC4")
        case .rose: return Color(hex: "#C94F7C")
        case .graphite: return Color(hex: "#5B6470")
        case .sand: return Color(hex: "#B5852E")
        case .highContrast: return Color(hex: "#0047FF")
        }
    }

    /// How strongly the accent tints window backgrounds (0 = not at all).
    var washStrength: Double {
        switch self {
        case .classic, .highContrast: return 0
        case .graphite: return 0.05
        default: return 0.07
        }
    }

    var wash: Color { washStrength == 0 ? .clear : accent.opacity(washStrength) }

    /// Three swatches for the picker.
    var swatches: [Color] { [accent, accent.opacity(0.55), accent.opacity(0.2)] }
}

/// Reads your chosen theme. Use `.themedBackground()` on a view to give it the theme's tinted background.
struct ThemedBackground: ViewModifier {
    @AppStorage("theme") private var theme: AppTheme = .classic
    func body(content: Content) -> some View {
        content
            .scrollContentBackground(theme == .classic ? .automatic : .hidden)
            .background {
                if theme != .classic {
                    ZStack {
                        Color(nsColor: .textBackgroundColor)
                        theme.wash
                    }
                    .ignoresSafeArea()
                }
            }
    }
}

/// Applies appearance, accent color and contrast to a whole window.
struct ThemedWindow: ViewModifier {
    @AppStorage("appearance") private var appearance: Appearance = .system
    @AppStorage("theme") private var theme: AppTheme = .classic
    @AppStorage("customAccent") private var customAccent = ""

    func body(content: Content) -> some View {
        content
            .tint(customAccent.isEmpty ? theme.accent : Color(hex: customAccent))
            // Light / Dark / Match system is set for the whole app at once (see Appearance.apply),
            // so every window and the menu bar window change together.
            .onAppear { appearance.apply() }
            .onChange(of: appearance) { appearance.apply() }
    }
}

extension Appearance {
    /// Switches every Pilot Mail window in one go. (SwiftUI's per-window setting can leave parts of a
    /// window in the old colors when going back to "Match system".)
    @MainActor func apply() {
        switch self {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        for w in NSApp.windows { w.invalidateShadow(); w.contentView?.needsDisplay = true }
    }
}

extension View {
    func themedBackground() -> some View { modifier(ThemedBackground()) }
    func themedWindow() -> some View { modifier(ThemedWindow()) }
}

/// Settings → Appearance.
struct AppearanceSettings: View {
    @AppStorage("appearance") private var appearance: Appearance = .system
    @AppStorage("theme") private var theme: AppTheme = .classic
    @AppStorage("customAccent") private var customAccent = ""
    @AppStorage("alwaysLoadRemote") private var alwaysLoadRemote = false
    @AppStorage(PilotLook.key) private var classic = false
    @AppStorage(DaySkyEnabled.key) private var daySky = true
    @AppStorage(DashboardTiles.key) private var dashTiles = false
    @AppStorage("reducedClutter") private var reducedClutter = false

    var body: some View {
        Form {
            Section("Look") {
                Picker("Look", selection: $classic) {
                    Text("Modern").tag(false)
                    Text("Original").tag(true)
                }
                .pickerStyle(.segmented)
                Text(classic
                     ? "Original: Pilot Mail as it looked before 4.0. No glass, no animated symbols, no hover buttons. (The ⌘K command bar works in both.)"
                     : "Modern: Liquid Glass on floating pieces, symbols and numbers that animate, buttons that appear when you point at an email, and a light trackpad tap when you tick off a to-do. Motion stops if Reduce Motion is on in System Settings.")
                    .font(.caption).foregroundStyle(.secondary)
                if !classic {
                    Toggle(isOn: $daySky) {
                        HStack(spacing: 6) { Text("Time-of-day colour"); DayPhaseIcon() }
                    }
                    Text("A soft sky that follows your day: dawn in the morning check-in, dusk in the evening one, and a light wash behind the To-dos heading. Its sun or moon shows where you are in the day.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Layout") {
                Toggle("Dashboard tiles for Insights and the morning check-in", isOn: $dashTiles)
                Text("Shows them as a grid of tiles you can take in at a glance, instead of a list you read top to bottom. Same information either way.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Accessibility") {
                Toggle("Reduced visual clutter", isOn: $reducedClutter)
                Text("Disables time-of-day sky, dashboard tiles, animated illustrations, and hover effects for a calmer, less distracting interface. Also respects system Reduce Motion and Increase Contrast settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Mode") {
                Picker("Appearance", selection: $appearance) {
                    ForEach(Appearance.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                Text("“Match system” follows your Mac, including automatic switching at sunset.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Color scheme") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 10)], spacing: 10) {
                    ForEach(AppTheme.allCases) { t in
                        Button { theme = t; customAccent = "" } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 3) {
                                    ForEach(0..<3, id: \.self) { i in
                                        RoundedRectangle(cornerRadius: 3).fill(t.swatches[i]).frame(height: 18)
                                    }
                                }
                                Text(t.rawValue).font(.callout)
                            }
                            .padding(8)
                            .background(t.wash == .clear ? Color.secondary.opacity(0.08) : t.wash, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(theme == t && customAccent.isEmpty ? t.accent : .clear, lineWidth: 2))
                        }
                        .buttonStyle(.plain)
                    }
                }
                HStack {
                    ColorPicker("Or pick your own accent color",
                                selection: Binding(get: { customAccent.isEmpty ? theme.accent : Color(hex: customAccent) },
                                                   set: { customAccent = $0.hexString }),
                                supportsOpacity: false)
                    if !customAccent.isEmpty { Button("Reset") { customAccent = "" }.controlSize(.small) }
                }
            }
        }
        .formStyle(.grouped)
    }
}
