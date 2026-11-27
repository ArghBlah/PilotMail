import SwiftUI

// MARK: - Features you can hide (8.0)
//
// Pilot Mail does a lot, and every tab and button is one more thing to look at. This counts (on this Mac only,
// never sent anywhere) when you use each optional part, so after a week or so Settings → Features can show
// what you never touch and let you hide it. Hiding never deletes anything: switch it back on and it's all there.

enum PilotFeature: String, CaseIterable, Identifiable {
    case today, setAside, upcoming, waiting, routines, focus

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: return "Today tab"
        case .setAside: return "Set Aside tab"
        case .upcoming: return "Upcoming tab"
        case .waiting: return "Waiting On tab"
        case .routines: return "Routines"
        case .focus: return "Focus button"
        }
    }

    var icon: String {
        switch self {
        case .today: return "sun.max"
        case .setAside: return "rectangle.stack"
        case .upcoming: return "calendar.badge.clock"
        case .waiting: return "hourglass"
        case .routines: return "repeat.circle"
        case .focus: return "scope"
        }
    }

    /// What it is, and what still works while it's hidden.
    var detail: String {
        switch self {
        case .today: return "Mail about today: due, reminders coming back, today's events."
        case .setAside: return "Mail you parked with S. While hidden, S still parks mail, and ⌘K → Show Set Aside opens it."
        case .upcoming: return "Reminders still to come back. While hidden, they still come back to your Inbox on time, and ⌘K → Show Upcoming opens it."
        case .waiting: return "Conversations where you're waiting for an answer. While hidden, you're still told when they reply."
        case .routines: return "The fourth area at the top of the window. While hidden, ⌘4 still opens it and routines still remind you."
        case .focus: return "The Focus button in the toolbar. While hidden, ⇧⌘F still starts Focus."
        }
    }

    /// The mail tab this feature is, if it is one.
    var tab: MailFilter? {
        switch self {
        case .today: return .today
        case .setAside: return .setAside
        case .upcoming: return .upcoming
        case .waiting: return .waiting
        default: return nil
        }
    }

    static func forTab(_ f: MailFilter) -> PilotFeature? { allCases.first { $0.tab == f } }
}

@MainActor
@Observable
final class Features {
    static let shared = Features()
    private static let hiddenKey = "hiddenFeatures"
    private static let usesKey = "featureUses"
    private static let lastKey = "featureLastUsed"
    private static let sinceKey = "featureTrackingSince"
    /// How long before a feature you haven't used counts as unused.
    static let week: TimeInterval = 7 * 24 * 3600

    var hidden: Set<String> = Set(UserDefaults.standard.stringArray(forKey: Features.hiddenKey) ?? []) {
        didSet { UserDefaults.standard.set(Array(hidden), forKey: Features.hiddenKey) }
    }
    private(set) var uses: [String: Int] = UserDefaults.standard.dictionary(forKey: Features.usesKey) as? [String: Int] ?? [:]
    private(set) var lastUsed: [String: Double] = UserDefaults.standard.dictionary(forKey: Features.lastKey) as? [String: Double] ?? [:]
    /// When counting started (the first launch of 8.0).
    let since: Date

    private init() {
        if let t = UserDefaults.standard.object(forKey: Features.sinceKey) as? Double {
            since = Date(timeIntervalSince1970: t)
        } else {
            since = Date()
            UserDefaults.standard.set(since.timeIntervalSince1970, forKey: Features.sinceKey)
        }
    }

    func isShown(_ f: PilotFeature) -> Bool { !hidden.contains(f.rawValue) }

    func setShown(_ f: PilotFeature, _ on: Bool) {
        if on { hidden.remove(f.rawValue) } else { hidden.insert(f.rawValue) }
    }

    /// Counts a use. At most once a minute per feature, so flicking between tabs doesn't inflate it.
    func used(_ f: PilotFeature) {
        let now = Date().timeIntervalSince1970
        if let last = lastUsed[f.rawValue], now - last < 60 { return }
        uses[f.rawValue, default: 0] += 1
        lastUsed[f.rawValue] = now
        UserDefaults.standard.set(uses, forKey: Features.usesKey)
        UserDefaults.standard.set(lastUsed, forKey: Features.lastKey)
    }

    func count(_ f: PilotFeature) -> Int { uses[f.rawValue] ?? 0 }
    func last(_ f: PilotFeature) -> Date? { lastUsed[f.rawValue].map { Date(timeIntervalSince1970: $0) } }

    /// Counting has run for a week, so "not used" means something.
    var hasAWeek: Bool { Date().timeIntervalSince(since) >= Features.week }

    /// Shown, and not used in the last week.
    var unused: [PilotFeature] {
        guard hasAWeek else { return [] }
        let cutoff = Date().addingTimeInterval(-Features.week)
        return PilotFeature.allCases.filter { isShown($0) && (last($0) ?? .distantPast) < cutoff }
    }
}

// MARK: - Settings → Features

struct FeaturesSettings: View {
    @Bindable var features = Features.shared

    var body: some View {
        Form {
            Section {
                if features.hasAWeek {
                    let unused = features.unused
                    if unused.isEmpty {
                        Label("You've used everything that's showing in the last week.", systemImage: "checkmark.circle")
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Not used in the last week: \(unused.map(\.title).joined(separator: ", ")).")
                            Button("Hide These") { for f in unused { features.setShown(f, false) } }
                        }
                    }
                } else {
                    let days = max(1, 7 - Int(Date().timeIntervalSince(features.since) / 86400))
                    Label("Pilot Mail is noticing what you use. Come back in \(days) day\(days == 1 ? "" : "s") to see what you never touch.",
                          systemImage: "eyes")
                }
            } footer: {
                Text("Counted on this Mac only, and never sent anywhere. Hiding something doesn't delete anything: switch it back on and it's all there.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Show") {
                ForEach(PilotFeature.allCases) { f in
                    Toggle(isOn: Binding(get: { features.isShown(f) }, set: { features.setShown(f, $0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(f.title, systemImage: f.icon)
                            Text(usage(f)).font(.caption).foregroundStyle(.secondary)
                            Text(f.detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func usage(_ f: PilotFeature) -> String {
        let n = features.count(f)
        guard n > 0, let last = features.last(f) else {
            return "Not used since \(features.since.formatted(date: .abbreviated, time: .omitted))"
        }
        return "Used \(n) time\(n == 1 ? "" : "s") · last \(last.formatted(.relative(presentation: .named)))"
    }
}
