import SwiftUI

// MARK: - Energy and context
//
// Each to-do can say how much energy it takes (low / medium / high) and where it can be done
// (at the computer, a phone call, out and about, at home). You say how you feel right now, and where you are,
// and Pilot Mail puts the to-dos that fit at the top, and focus mode suggests those first.
// "How I feel" resets each morning, because yesterday's energy says nothing about today.

enum Energy: Int, CaseIterable, Identifiable {
    case low = 1, medium = 2, high = 3
    var id: Int { rawValue }
    var label: String { ["", "Low", "Medium", "High"][rawValue] }
    var icon: String { ["", "battery.25percent", "battery.50percent", "battery.100percent"][rawValue] }
    var color: Color { [Color.clear, .mint, .blue, .orange][rawValue] }
    /// How it reads on a to-do.
    var needs: String { ["", "Low energy", "Some energy", "Lots of energy"][rawValue] }
    /// How it reads about you.
    var feeling: String { ["", "Running low", "Doing OK", "Full of beans"][rawValue] }
}

enum TodoPlace: String, CaseIterable, Identifiable {
    case computer, phone, errand, home
    var id: String { rawValue }
    var label: String {
        switch self {
        case .computer: return "At the computer"
        case .phone: return "Phone call"
        case .errand: return "Out & about"
        case .home: return "At home"
        }
    }
    var short: String {
        switch self {
        case .computer: return "Computer"
        case .phone: return "Phone"
        case .errand: return "Out"
        case .home: return "Home"
        }
    }
    var icon: String {
        switch self {
        case .computer: return "laptopcomputer"
        case .phone: return "phone"
        case .errand: return "car"
        case .home: return "house"
        }
    }
}

extension TodoItem {
    var energy: Energy? {
        get { Energy(rawValue: energyRaw) }
        set { energyRaw = newValue?.rawValue ?? 0 }
    }
    var place: TodoPlace? {
        get { TodoPlace(rawValue: placeRaw) }
        set { placeRaw = newValue?.rawValue ?? "" }
    }
    /// Where it happens, guessing "at the computer" for to-dos that came from an email.
    var likelyPlace: TodoPlace? { place ?? (conversationKey != nil ? .computer : nil) }
}

/// How you feel and where you are, right now.
@MainActor @Observable
final class EnergyNow {
    static let shared = EnergyNow()
    private let d = UserDefaults.standard

    private(set) var level: Energy?
    var place: TodoPlace? { didSet { d.set(place?.rawValue, forKey: "placeNow") } }
    /// On the To-dos page: show only the ones that fit (instead of just putting them first).
    var onlyFits: Bool { didSet { d.set(onlyFits, forKey: "energyOnlyFits") } }

    private init() {
        let d = UserDefaults.standard
        if d.string(forKey: "energyDay") == DayRhythm.dayKey(Date()) {
            level = Energy(rawValue: d.integer(forKey: "energyLevel"))
        }
        place = TodoPlace(rawValue: d.string(forKey: "placeNow") ?? "")
        onlyFits = d.bool(forKey: "energyOnlyFits")
    }

    func set(_ e: Energy?) {
        level = e
        d.set(e?.rawValue ?? 0, forKey: "energyLevel")
        d.set(DayRhythm.dayKey(Date()), forKey: "energyDay")
    }

    /// Yesterday's energy doesn't count. Called by the day's rhythm loop.
    func newDayCheck() {
        if level != nil, d.string(forKey: "energyDay") != DayRhythm.dayKey(Date()) { level = nil }
    }

    var isSet: Bool { level != nil || place != nil }

    /// Does this to-do suit you right now? Unknowns count as fitting; only clear mismatches don't.
    func fits(_ t: TodoItem) -> Bool {
        if let level, let e = t.energy, e.rawValue > level.rawValue { return false }
        if let place, let p = t.likelyPlace, p != place { return false }
        return true
    }

    /// A clear match: it says it suits how you feel (or is quick), and where you are.
    func goodFit(_ t: TodoItem) -> Bool {
        guard isSet, fits(t) else { return false }
        var signal = false
        if let level {
            if let e = t.energy { signal = e.rawValue <= level.rawValue }
            else if level == .low, let est = t.estimateMinutes, est <= 15 { signal = true }   // quick ones suit low days
        }
        if let place, t.likelyPlace == place { signal = true }
        return signal
    }

    /// For focus mode's suggestions: a nudge up for good fits, down for mismatches.
    func score(_ t: TodoItem) -> Double {
        guard isSet else { return 0 }
        if !fits(t) { return -60 }
        return goodFit(t) ? 30 : 0
    }
}

// MARK: - Views

/// "Energy: Low · Medium · High   Where: Computer · Phone · Out · Home". On the To-dos page, in focus mode,
/// the morning check-in and the menu bar.
struct EnergyBar: View {
    @State private var now = EnergyNow.shared
    var showOnlyFits = false
    var compact = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) { energyPart; placePart; extras; Spacer(minLength: 0) }
            VStack(alignment: .leading, spacing: 6) { energyPart; placePart; extras }
        }
        .font(compact ? .caption : .callout)
    }

    private var energyPart: some View {
        HStack(spacing: 4) {
            Text("Energy").foregroundStyle(.secondary)
            ForEach(Energy.allCases) { e in
                pill(e.label, icon: e.icon, on: now.level == e, color: e.color) { now.set(now.level == e ? nil : e) }
                    .help(e.feeling)
            }
        }
    }

    private var placePart: some View {
        HStack(spacing: 4) {
            Text("Where").foregroundStyle(.secondary)
            ForEach(TodoPlace.allCases) { p in
                pill(p.short, icon: p.icon, on: now.place == p, color: .indigo) { now.place = now.place == p ? nil : p }
                    .help(p.label)
            }
        }
    }

    @ViewBuilder private var extras: some View {
        if showOnlyFits && now.isSet {
            Toggle("Only show what fits", isOn: $now.onlyFits).toggleStyle(.checkbox).fixedSize()
        }
        if now.isSet && !compact {
            Button("Clear") { now.set(nil); now.place = nil }.buttonStyle(.link)
        }
        if !compact {
            Button { } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("Say how you feel and where you are. To-dos marked with a matching energy and place go to the top, and focus mode suggests them first. Set a to-do's energy and place in its Energy row. Your energy resets each morning.")
        }
    }

    private func pill(_ text: String, icon: String, on: Bool, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: icon)
                if !compact { Text(text) }
            }
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Capsule().fill(on ? color.opacity(0.25) : Color.secondary.opacity(0.08)))
            .overlay(Capsule().strokeBorder(on ? color : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

/// The Energy row in a to-do: how much it takes, and where it can be done.
struct EnergyRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem

    var body: some View {
        TodoFieldRow {
            Label("Energy", systemImage: "bolt")
        } controls: {
            Menu(todo.energy?.needs ?? "Not set") {
                Button("Not set") { todo.energy = nil; model.save() }
                Divider()
                ForEach(Energy.allCases) { e in Button(e.needs) { todo.energy = e; model.save() } }
            }
            .fixedSize()
            Menu(todo.place?.label ?? (todo.likelyPlace.map { "\($0.label) (guess)" } ?? "Anywhere")) {
                Button("Anywhere") { todo.place = nil; model.save() }
                Divider()
                ForEach(TodoPlace.allCases) { p in Button(p.label) { todo.place = p; model.save() } }
            }
            .fixedSize()
            Button { } label: { Image(systemName: "info.circle") }
                .buttonStyle(.borderless).foregroundStyle(.secondary)
                .help("When you tell Pilot Mail how you feel and where you are (top of the To-dos page), to-dos that match go first. To-dos from an email are guessed as “At the computer”.")
        }
    }
}

/// Little chips in to-do lists.
struct EnergyChips: View {
    let todo: TodoItem
    var body: some View {
        if !todo.done {
            if let e = todo.energy { Chip(text: e.needs, color: e.color, icon: e.icon) }
            if let p = todo.place { Chip(text: p.short, color: .indigo, icon: p.icon) }
        }
    }
}
