import SwiftUI

// MARK: - Time-of-day colour (4.2)
//
// A soft sky behind the check-ins and along the top of the To-dos page: dawn in the morning,
// clear day, golden late afternoon, dusk in the evening, deep blue at night. A gentle
// "where am I in my day" cue. Modern look only; switch it off in Settings → Appearance.

enum DayPhase: String {
    case dawn, day, golden, dusk, night

    static func at(_ date: Date = Date()) -> DayPhase {
        switch Calendar.current.component(.hour, from: date) {
        case 5..<10: return .dawn
        case 10..<16: return .day
        case 16..<19: return .golden
        case 19..<22: return .dusk
        default: return .night
        }
    }

    /// Top to bottom. Soft on purpose: this sits behind text.
    var colors: [Color] {
        switch self {
        case .dawn:   return [Color(hex: "#F9C7B6"), Color(hex: "#FBE3C4"), Color(hex: "#FFF6E8")]
        case .day:    return [Color(hex: "#BFE0F7"), Color(hex: "#E1F0FB"), Color(hex: "#F7FBFE")]
        case .golden: return [Color(hex: "#F8C77E"), Color(hex: "#FBE0B0"), Color(hex: "#FFF4E2")]
        case .dusk:   return [Color(hex: "#8E7CC3"), Color(hex: "#D9A7C7"), Color(hex: "#F6E3E8")]
        case .night:  return [Color(hex: "#1F2A4D"), Color(hex: "#34406B"), Color(hex: "#55608A")]
        }
    }

    var symbol: String {
        switch self {
        case .dawn: return "sunrise.fill"
        case .day: return "sun.max.fill"
        case .golden: return "sun.haze.fill"
        case .dusk: return "sunset.fill"
        case .night: return "moon.stars.fill"
        }
    }

    var symbolColor: Color {
        switch self {
        case .dawn, .golden: return .orange
        case .day: return .yellow
        case .dusk: return .pink
        case .night: return Color(hex: "#C9D3FF")
        }
    }
}

/// Whether time-of-day colour is showing (Modern look, the setting on, and not in reduced clutter mode).
struct DaySkyEnabled {
    static let key = "timeOfDayColour"
    static var on: Bool {
        PilotLook.modern
        && (UserDefaults.standard.object(forKey: key) as? Bool ?? true)
        && !(UserDefaults.standard.object(forKey: "reducedClutter") as? Bool ?? false)
    }
}

/// The sky itself. `strength` keeps it quiet where there's a lot of text (the To-dos header uses less).
struct DaySky: View {
    var phase: DayPhase? = nil            // nil = right now (and it follows the clock)
    var strength: Double = 1
    @Environment(\.colorScheme) private var scheme
    @AppStorage(PilotLook.key) private var classic = false
    @AppStorage(DaySkyEnabled.key) private var enabled = true

    var body: some View {
        if classic || !enabled {
            Color.clear
        } else {
            TimelineView(.everyMinute) { ctx in
                let p = phase ?? DayPhase.at(ctx.date)
                LinearGradient(colors: p.colors, startPoint: .top, endPoint: .bottom)
                    // In dark mode, the same sky but dimmed, so it never glares.
                    .opacity((scheme == .dark ? 0.32 : 0.75) * strength)
                    .animation(.easeInOut(duration: 2), value: p)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

extension View {
    /// Puts the day's sky behind a view (check-ins), fading out towards the bottom.
    func daySkyBackground(_ phase: DayPhase? = nil, strength: Double = 1) -> some View {
        background(alignment: .top) {
            DaySky(phase: phase, strength: strength)
                .mask(LinearGradient(colors: [.black, .black, .black.opacity(0)], startPoint: .top, endPoint: .bottom))
        }
    }
}

/// A small sun / moon for the current part of the day, next to a heading.
struct DayPhaseIcon: View {
    var phase: DayPhase? = nil
    @AppStorage(PilotLook.key) private var classic = false
    @AppStorage(DaySkyEnabled.key) private var enabled = true
    var body: some View {
        if !classic && enabled {
            TimelineView(.everyMinute) { ctx in
                let p = phase ?? DayPhase.at(ctx.date)
                Image(systemName: p.symbol)
                    .symbolRenderingMode(.multicolor)
                    .foregroundStyle(p.symbolColor)
                    .help("It's \(p.rawValue == "day" ? "daytime" : p.rawValue)")
            }
        }
    }
}

// MARK: - Warmer empty screens (4.2)

/// An empty screen with a little warmth: a soft illustration, a kind line, and one useful next step.
/// In the Original look it's the plain system version, as before.
struct PilotEmpty: View {
    let title: String
    let symbol: String
    var message: String = ""
    var tint: Color = .accentColor
    /// A second, smaller symbol tucked into the illustration's corner.
    var accent: String? = nil
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    @AppStorage(PilotLook.key) private var classic = false
    @AppStorage("reducedClutter") private var reducedClutter = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var floating = false

    var body: some View {
        if classic || reducedClutter {
            ContentUnavailableView {
                Label(title, systemImage: symbol)
            } description: {
                if !message.isEmpty { Text(message) }
            } actions: {
                if let actionTitle, let action { Button(actionTitle, action: action) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 14) {
                illustration
                Text(title).font(.title3.bold()).multilineTextAlignment(.center)
                if !message.isEmpty {
                    Text(message)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 340)
                }
                if let actionTitle, let action {
                    Button(actionTitle, action: action)
                        .pilotGlassButtons(prominent: true)
                        .controlSize(.large)
                        .padding(.top, 4)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onAppear {
                guard !reduceMotion else { return }
                floating = true
            }
        }
    }

    private var illustration: some View {
        ZStack {
            // A soft glow and two "hills", so it reads as a little scene rather than a lone icon.
            Circle()
                .fill(RadialGradient(colors: [tint.opacity(0.30), tint.opacity(0.0)], center: .center, startRadius: 6, endRadius: 80))
                .frame(width: 160, height: 160)
            Ellipse().fill(tint.opacity(0.12)).frame(width: 150, height: 34).offset(x: -18, y: 46)
            Ellipse().fill(tint.opacity(0.18)).frame(width: 120, height: 26).offset(x: 26, y: 52)
            Image(systemName: symbol)
                .font(.system(size: 50, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint.gradient)
                .offset(y: floating ? -4 : 2)
                .animation(reduceMotion ? nil : .easeInOut(duration: 3).repeatForever(autoreverses: true), value: floating)
            if let accent {
                Image(systemName: accent)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(tint)
                    .padding(7)
                    .background(Circle().fill(.background))
                    .overlay(Circle().strokeBorder(tint.opacity(0.25)))
                    .offset(x: 36, y: -30)
                    .offset(y: floating ? 2 : -2)
                    .animation(reduceMotion ? nil : .easeInOut(duration: 3).repeatForever(autoreverses: true), value: floating)
            }
        }
        .frame(height: 150)
        .accessibilityHidden(true)
    }
}

// MARK: - Dashboard tiles (4.3)
//
// An optional layout for Insights and the morning check-in: a grid of tiles you take in at a glance,
// instead of a list you read top to bottom. Settings → Appearance → Dashboard tiles. Off by default.
// Disabled in Reduced Visual Clutter mode.

enum DashboardTiles {
    static let key = "dashboardTiles"
    static var enabled: Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool ?? false)
        && !(UserDefaults.standard.object(forKey: "reducedClutter") as? Bool ?? false)
    }
}

/// One tile: a coloured symbol and title, then whatever goes inside.
struct DashTile<Content: View>: View {
    let title: String
    let symbol: String
    var tint: Color = .accentColor
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 22, height: 22)
                    .background(RoundedRectangle(cornerRadius: 6).fill(tint.gradient))
                Text(title).font(.headline)
            }
            content
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(14)
        .background(.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
    }
}
