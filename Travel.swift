import SwiftUI
import MapKit
import CoreLocation

// MARK: - When to leave (6.2)
//
// For events and to-dos with a place, Pilot Mail works out when to leave so you arrive early (15 minutes by
// default), and tells you: a nudge 10 minutes before, then "Time to leave". It also shows the leave time in the
// calendar list, the menu bar and the menu bar window.
//
// - Travel times come from Apple Maps (free, built into macOS, no key): by car, public transport or on foot.
//   Further ahead it uses typical traffic for that time of day; within the hour it asks again with live traffic,
//   and says when traffic is heavier than usual.
// - Weather comes from Open-Meteo (free for personal use, no account or key): rain, snow, cold, heat or strong
//   wind at the place around then. Rain adds 5 minutes to a drive, snow 10.
// - Trips start from where this Mac is (it asks for Location permission once), or from the address in
//   Settings → Travel when location is off.
// - Each event and to-do can have its own way of getting there (or "Not travelling"); otherwise your usual one.
// - Places that aren't places (Zoom, Meet, Teams, links, phone numbers) are skipped.
// - Plans are worked out up to 14 hours ahead. The notifications are handed to macOS, so they still arrive if
//   Pilot Mail quits after planning (with the last travel time it had).

enum TravelMode: String, Codable, CaseIterable, Identifiable {
    case usual = ""            // whatever Settings → Travel says
    case drive, transit, walk
    case none                  // not going anywhere (for this one)

    var id: String { rawValue }

    var label: String {
        switch self {
        case .usual: return "Usual"
        case .drive: return "Drive"
        case .transit: return "Transit"
        case .walk: return "Walk"
        case .none: return "Not travelling"
        }
    }
    /// "25 min drive"
    var noun: String {
        switch self {
        case .transit: return "by transit"
        case .walk: return "walk"
        default: return "drive"
        }
    }
    var icon: String {
        switch self {
        case .transit: return "tram.fill"
        case .walk: return "figure.walk"
        case .none: return "nosign"
        default: return "car.fill"
        }
    }
    var mapKit: MKDirectionsTransportType {
        switch self {
        case .transit: return .transit
        case .walk: return .walking
        default: return .automobile
        }
    }
}

/// One worked-out trip.
struct TripPlan: Codable, Equatable {
    let key: String               // "event|…" or "todo|…"
    let title: String
    let start: Date
    let place: String
    let mode: TravelMode          // never .usual / .none here
    let minutes: Int              // travel time used (live when close, otherwise typical)
    let typicalMinutes: Int?
    let weatherTip: String?
    let extraMinutes: Int         // added for the weather
    let early: Int
    let leaveAt: Date
    let checkedAt: Date

    /// Live traffic noticeably worse than usual for that time.
    var heavier: Bool {
        guard mode == .drive, let t = typicalMinutes else { return false }
        return minutes >= t + max(5, t / 5)
    }
    var leaveText: String { leaveAt.formatted(date: .omitted, time: .shortened) }
    var travelText: String { "\(minutes) min \(mode.noun)" + (heavier ? ", traffic heavier than usual" : "") }
}

// MARK: - Where you are

@MainActor
final class HereFinder: NSObject, CLLocationManagerDelegate {
    static let shared = HereFinder()
    private let manager = CLLocationManager()
    private var waiters: [CheckedContinuation<CLLocation?, Never>] = []
    private var last: CLLocation?

    private override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyHundredMeters
    }

    var denied: Bool { manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted }

    /// Where this Mac is (at most 10 minutes old), or nil if location is off or can't be found.
    func current() async -> CLLocation? {
        if let last, Date().timeIntervalSince(last.timestamp) < 600 { return last }
        guard !denied else { return nil }
        return await withCheckedContinuation { c in
            waiters.append(c)
            if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
            else { manager.requestLocation() }
            Task {
                try? await Task.sleep(for: .seconds(20))
                self.finish(nil)                    // no answer: give up for now
            }
        }
    }

    private func finish(_ loc: CLLocation?) {
        if let loc { last = loc }
        let w = waiters
        waiters = []
        for c in w { c.resume(returning: loc ?? last) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let loc = locations.last
        Task { @MainActor in self.finish(loc) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        Task { @MainActor in
            switch status {
            case .notDetermined: break                       // still waiting for your answer
            case .denied, .restricted: self.finish(nil)
            default: self.manager.requestLocation()         // allowed
            }
        }
    }
}

// MARK: - Maps and weather

enum TripMaths {
    // Pilot Mail needs macOS 27, so only the newer MapKit way is used (the old placemark one is deprecated).
    static func mapItem(_ c: CLLocationCoordinate2D) -> MKMapItem {
        MKMapItem(location: CLLocation(latitude: c.latitude, longitude: c.longitude), address: nil)
    }

    static func coordinate(of item: MKMapItem) -> CLLocationCoordinate2D { item.location.coordinate }

    /// Travel time in minutes. `arrival` uses typical traffic for then; `departure` now uses live traffic.
    static func minutes(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D, mode: TravelMode,
                        arrival: Date? = nil, departure: Date? = nil) async -> Int? {
        let r = MKDirections.Request()
        r.source = mapItem(a)
        r.destination = mapItem(b)
        r.transportType = mode.mapKit
        if let arrival { r.arrivalDate = arrival }
        if let departure { r.departureDate = departure }
        guard let eta = try? await MKDirections(request: r).calculateETA() else { return nil }
        return max(1, Int((eta.expectedTravelTime / 60).rounded(.up)))
    }

    /// Words that mean the "place" is online or a phone call.
    static func isVirtual(_ place: String) -> Bool {
        let p = place.lowercased()
        let words = ["zoom", "meet.google", "google meet", "teams", "webex", "facetime", "skype", "whereby", "discord",
                     "http://", "https://", "www.", "online", "virtual", "phone call", "call me", "dial-in", "dial in"]
        if words.contains(where: p.contains) { return true }
        let digits = p.filter(\.isNumber).count
        return digits >= 9 && Double(digits) / Double(max(1, p.count)) > 0.5      // mostly a phone number
    }
}

/// Hourly weather from Open-Meteo, kept for half an hour per place.
enum TripWeather {
    private struct Response: Decodable {
        struct Hourly: Decodable {
            let time: [Double]
            let temperature_2m: [Double?]?
            let precipitation_probability: [Double?]?
            let snowfall: [Double?]?
            let wind_speed_10m: [Double?]?
        }
        let hourly: Hourly?
    }

    @MainActor private static var cache: [String: (at: Date, data: Response)] = [:]
    private static var fahrenheit: Bool { Locale.current.measurementSystem == .us }

    /// A short tip for around `date`, and minutes to add to the trip. nil if nothing worth saying.
    @MainActor static func tip(at c: CLLocationCoordinate2D, date: Date, mode: TravelMode) async -> (String, Int)? {
        let key = String(format: "%.2f,%.2f", c.latitude, c.longitude)
        var data = cache[key].flatMap { Date().timeIntervalSince($0.at) < 1800 ? $0.data : nil }
        if data == nil {
            let unit = fahrenheit ? "&temperature_unit=fahrenheit&wind_speed_unit=mph" : ""
            let s = "https://api.open-meteo.com/v1/forecast?latitude=\(c.latitude)&longitude=\(c.longitude)"
                + "&hourly=temperature_2m,precipitation_probability,snowfall,wind_speed_10m&forecast_days=3&timeformat=unixtime\(unit)"
            guard let url = URL(string: s), let got = try? await URLSession.shared.data(from: url),
                  let r = try? JSONDecoder().decode(Response.self, from: got.0) else { return nil }
            cache[key] = (Date(), r)
            data = r
        }
        guard let h = data?.hourly, !h.time.isEmpty else { return nil }
        let t = date.timeIntervalSince1970
        let i = h.time.indices.min { abs(h.time[$0] - t) < abs(h.time[$1] - t) }!
        guard abs(h.time[i] - t) < 3 * 3600 else { return nil }
        func v(_ a: [Double?]?) -> Double? { a.flatMap { i < $0.count ? $0[i] : nil } ?? nil }

        var tips: [String] = []
        var extra = 0
        let rain = v(h.precipitation_probability) ?? 0
        if let snow = v(h.snowfall), snow >= 0.1 {
            tips.append("Snow likely: dress warm, roads may be slow")
            if mode != .walk { extra += 10 }
        } else if rain >= 60 {
            tips.append("Rain likely (\(Int(rain))%): take an umbrella")
            if mode == .drive { extra += 5 }
        } else if rain >= 40 {
            tips.append("Might rain (\(Int(rain))%): umbrella just in case")
        }
        if let temp = v(h.temperature_2m) {
            let deg = "\(Int(temp.rounded()))°"
            if temp <= (fahrenheit ? 40 : 4) { tips.append("Cold (\(deg)): bring a coat") }
            else if temp >= (fahrenheit ? 90 : 32) { tips.append("Hot (\(deg)): bring water") }
        }
        if let wind = v(h.wind_speed_10m), wind >= (fahrenheit ? 30 : 50) { tips.append("Very windy") }
        guard !tips.isEmpty else { return nil }
        return (tips.prefix(2).joined(separator: ". "), extra)
    }
}

// MARK: - The planner

@MainActor @Observable
final class TravelPlanner {
    static let shared = TravelPlanner()

    private(set) var plans: [String: TripPlan] = [:]
    /// Why a trip couldn't be planned ("Couldn't find “Room 4B” on the map"), for the editors.
    private(set) var problems: [String: String] = [:]

    // Settings → Travel
    var enabled: Bool { didSet { d.set(enabled, forKey: "travelOn"); if !enabled { clearAll() } } }
    var usual: TravelMode { didSet { d.set(usual.rawValue, forKey: "travelUsual"); invalidateAll() } }
    var early: Int { didSet { d.set(early, forKey: "travelEarly"); invalidateAll() } }
    var homeAddress: String { didSet { d.set(homeAddress, forKey: "travelHome"); homeCoord = nil; invalidateAll() } }
    var weatherOn: Bool { didSet { d.set(weatherOn, forKey: "travelWeather"); invalidateAll() } }

    @ObservationIgnored private let d = UserDefaults.standard
    /// Each event's own choice ("event|<id>", "series|<key>", "new|<title>|<minute>").
    @ObservationIgnored private var modes: [String: String]
    @ObservationIgnored private var places: [String: [Double]] = [:]      // place text → [lat, lon]
    @ObservationIgnored private var notFound: [String: Date] = [:]
    @ObservationIgnored private var homeCoord: CLLocationCoordinate2D?
    @ObservationIgnored private var busy = false
    @ObservationIgnored private var toldNow: Set<String> = []
    /// Trips that couldn't be planned, so they're tried again after 15 minutes, not every minute.
    @ObservationIgnored private var failedAt: [String: Date] = [:]

    private init() {
        let d = UserDefaults.standard
        enabled = d.object(forKey: "travelOn") as? Bool ?? true
        usual = TravelMode(rawValue: d.string(forKey: "travelUsual") ?? "drive") ?? .drive
        early = d.object(forKey: "travelEarly") as? Int ?? 15
        homeAddress = d.string(forKey: "travelHome") ?? ""
        weatherOn = d.object(forKey: "travelWeather") as? Bool ?? true
        modes = d.dictionary(forKey: "travelModes") as? [String: String] ?? [:]
        if let saved = d.dictionary(forKey: "travelPlaces") as? [String: [Double]] { places = saved }
    }

    // MARK: Choices per event

    private static func newKey(_ title: String, _ start: Date) -> String {
        "new|\(title)|\(Int(start.timeIntervalSince1970 / 60))"
    }

    func mode(for e: CalEvent) -> TravelMode {
        let raw = modes["event|\(e.id)"] ?? e.seriesKey.flatMap { modes["series|\($0)"] } ?? modes[Self.newKey(e.title, e.start)]
        return TravelMode(rawValue: raw ?? "") ?? .usual
    }

    /// Saves the choice made in the event editor. `event` is nil for a new event (matched by title and time).
    func setMode(_ m: TravelMode, event: CalEvent?, title: String, start: Date) {
        if let e = event {
            modes["event|\(e.id)"] = m.rawValue
            if let s = e.seriesKey { modes["series|\(s)"] = m.rawValue }     // the other repeats too
        } else {
            modes[Self.newKey(title, start)] = m.rawValue
        }
        d.set(modes, forKey: "travelModes")
        invalidateAll()
    }

    private func resolved(_ m: TravelMode) -> TravelMode { m == .usual ? usual : m }

    // MARK: What needs planning

    private struct Trip { let key: String; let title: String; let start: Date; let place: String; let mode: TravelMode }

    private func trips(_ model: AppModel) -> [Trip] {
        let now = Date(), until = now.addingTimeInterval(14 * 3600)
        var out: [Trip] = []
        for e in model.events where !e.allDay && e.start > now && e.start < until {
            let place = e.location.trimmingCharacters(in: .whitespacesAndNewlines)
            let m = resolved(mode(for: e))
            guard !place.isEmpty, m != .none, !TripMaths.isVirtual(place) else { continue }
            out.append(Trip(key: "event|\(e.id)", title: e.title, start: e.start, place: place, mode: m))
        }
        for t in model.todos where !t.done && t.deletedAt == nil {
            let place = t.locationText.trimmingCharacters(in: .whitespacesAndNewlines)
            let m = resolved(t.travel)
            guard !place.isEmpty, m != .none, !TripMaths.isVirtual(place),
                  let when = t.blockStart ?? t.dueDate, when > now, when < until else { continue }
            out.append(Trip(key: "todo|\(t.id)", title: t.title, start: when, place: place, mode: m))
        }
        return out
    }

    // MARK: Planning

    /// Called every minute. Plans new trips, re-checks close ones with live traffic, and drops finished ones.
    func update(_ model: AppModel) async {
        guard enabled, !busy else { return }
        busy = true
        defer { busy = false }
        let list = trips(model)
        let keys = Set(list.map(\.key))
        for k in plans.keys where !keys.contains(k) { drop(k) }
        problems = problems.filter { keys.contains($0.key) }

        var here: CLLocationCoordinate2D?
        for trip in list {
            if let p = plans[trip.key], !needsCheck(p, trip) { continue }
            let attempt = "\(trip.key)|\(trip.mode.rawValue)|\(trip.place)|\(trip.start.timeIntervalSince1970)"
            if let t = failedAt[attempt], Date().timeIntervalSince(t) < 900 { continue }
            if here == nil { here = await start() }
            guard let from = here else { problems[trip.key] = "Pilot Mail doesn't know where you are. Turn on Location for it in System Settings → Privacy & Security, or add a starting address in Settings → Travel."; return }
            guard let to = await coordinate(of: trip.place, near: from) else {
                problems[trip.key] = "Couldn't find “\(trip.place)” on the map. A street address or a place name works best."
                failedAt[attempt] = Date()
                continue
            }
            let arrive = trip.start.addingTimeInterval(Double(-early * 60))
            let typical = await TripMaths.minutes(from: from, to: to, mode: trip.mode, arrival: arrive)
            var live: Int?
            if trip.mode == .drive, let t = typical, arrive.addingTimeInterval(Double(-t * 60) - 3600) < Date() {
                live = await TripMaths.minutes(from: from, to: to, mode: trip.mode, departure: Date())
            }
            guard let minutes = live ?? typical else {
                failedAt[attempt] = Date()
                problems[trip.key] = trip.mode == .transit
                    ? "Apple Maps has no public transport times for this trip. Try Drive or Walk."
                    : "Apple Maps couldn't work out a route there."
                continue
            }
            var tip: (String, Int)?
            if weatherOn { tip = await TripWeather.tip(at: to, date: trip.start, mode: trip.mode) }
            let leave = arrive.addingTimeInterval(Double(-(minutes + (tip?.1 ?? 0)) * 60))
            let plan = TripPlan(key: trip.key, title: trip.title, start: trip.start, place: trip.place, mode: trip.mode,
                                minutes: minutes, typicalMinutes: live == nil ? nil : typical,
                                weatherTip: tip?.0, extraMinutes: tip?.1 ?? 0, early: early,
                                leaveAt: leave, checkedAt: Date())
            problems[trip.key] = nil
            let changed = plans[trip.key].map { abs($0.leaveAt.timeIntervalSince(leave)) >= 60 || $0.weatherTip != plan.weatherTip } ?? true
            plans[trip.key] = plan
            if changed { notify(plan) }
        }
    }

    /// Something changed, or it's been a while: every hour, every 5 minutes in the last 90 before leaving.
    private func needsCheck(_ p: TripPlan, _ t: Trip) -> Bool {
        if p.start != t.start || p.place != t.place || p.mode != t.mode || p.title != t.title || p.early != early { return true }
        let age = Date().timeIntervalSince(p.checkedAt)
        let toLeave = p.leaveAt.timeIntervalSinceNow
        if toLeave < -120 { return false }                  // already time to go: leave it be
        return age > (toLeave < 90 * 60 ? 300 : 3600)
    }

    private func start() async -> CLLocationCoordinate2D? {
        if let here = await HereFinder.shared.current() { return here.coordinate }
        let home = homeAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !home.isEmpty else { return nil }
        if let homeCoord { return homeCoord }
        homeCoord = await coordinate(of: home, near: nil)
        return homeCoord
    }

    /// Finds a place on the map (searching near you first), remembered for next time.
    private func coordinate(of place: String, near: CLLocationCoordinate2D?) async -> CLLocationCoordinate2D? {
        let key = place.lowercased()
        if let c = places[key], c.count == 2 { return CLLocationCoordinate2D(latitude: c[0], longitude: c[1]) }
        if let when = notFound[key], Date().timeIntervalSince(when) < 3600 { return nil }
        let r = MKLocalSearch.Request()
        r.naturalLanguageQuery = place
        if let near { r.region = MKCoordinateRegion(center: near, latitudinalMeters: 150_000, longitudinalMeters: 150_000) }
        guard let item = try? await MKLocalSearch(request: r).start().mapItems.first else {
            notFound[key] = Date()
            return nil
        }
        let c = TripMaths.coordinate(of: item)
        places[key] = [c.latitude, c.longitude]
        if places.count > 300 { places.removeValue(forKey: places.keys.first!) }
        d.set(places, forKey: "travelPlaces")
        return c
    }

    // MARK: Telling you

    private func notify(_ p: TripPlan) {
        let tip = p.weatherTip.map { " \($0)." } ?? ""
        let early = p.early > 0 ? " You'll be \(p.early) min early." : ""
        Notifier.schedule(id: "trip.\(p.key).nudge", title: "Leave at \(p.leaveText) for \(p.title)",
                          body: "\(Self.cap(p.travelText)). Time to start wrapping up.\(tip)",
                          at: p.leaveAt.addingTimeInterval(-600), level: .normal, group: .calendar)
        Notifier.schedule(id: "trip.\(p.key).go", title: "Time to leave for \(p.title)",
                          body: "\(Self.cap(p.travelText)) to \(p.place).\(tip)\(early)",
                          at: p.leaveAt, level: .urgent, group: .calendar)
        // Planned late (the leave time has already passed, but not the event): say so once, now.
        if p.leaveAt <= Date(), p.start > Date(), !toldNow.contains(p.key) {
            toldNow.insert(p.key)
            Notifier.now(title: "Leave now for \(p.title)", body: "\(Self.cap(p.travelText)). It starts at \(p.start.formatted(date: .omitted, time: .shortened)).\(tip)", level: .urgent, group: .calendar)
        }
    }

    private static func cap(_ s: String) -> String { s.prefix(1).uppercased() + String(s.dropFirst()) }

    private func drop(_ key: String) {
        plans[key] = nil
        Notifier.cancel(id: "trip.\(key).nudge")
        Notifier.cancel(id: "trip.\(key).go")
    }

    private func clearAll() { for k in plans.keys { drop(k) } }

    /// Re-plan everything at the next update (a setting changed).
    func invalidateAll() {
        for k in plans.keys {
            if let p = plans[k] {
                plans[k] = TripPlan(key: p.key, title: p.title, start: p.start, place: p.place, mode: p.mode,
                                    minutes: p.minutes, typicalMinutes: p.typicalMinutes, weatherTip: p.weatherTip,
                                    extraMinutes: p.extraMinutes, early: p.early, leaveAt: p.leaveAt, checkedAt: .distantPast)
            }
        }
    }

    // MARK: For the views

    func plan(for e: CalEvent) -> TripPlan? { plans["event|\(e.id)"] }
    func plan(for t: TodoItem) -> TripPlan? { plans["todo|\(t.id)"] }
    func problem(for e: CalEvent) -> String? { problems["event|\(e.id)"] }
    func problem(for t: TodoItem) -> String? { problems["todo|\(t.id)"] }

    /// The next trip whose leave time is within `minutes` (or has just passed, before the event starts).
    func nextLeave(within minutes: Int) -> TripPlan? {
        let now = Date()
        return plans.values
            .filter { $0.start > now && $0.leaveAt.timeIntervalSince(now) <= Double(minutes * 60) }
            .min { $0.leaveAt < $1.leaveAt }
    }
}

// MARK: - To-dos with a place

extension TodoItem {
    var travel: TravelMode {
        get { TravelMode(rawValue: travelRaw) ?? .usual }
        set { travelRaw = newValue.rawValue }
    }
}

// MARK: - Views

/// "Leave 2:35 · 25 min drive" (orange when it's nearly time).
struct LeaveLabel: View {
    let plan: TripPlan
    var body: some View {
        let soon = plan.leaveAt.timeIntervalSinceNow < 15 * 60
        Label("Leave \(plan.leaveText) · \(plan.travelText)", systemImage: plan.mode.icon)
            .foregroundStyle(soon ? Color.orange : Color.secondary)
            .help(plan.weatherTip.map { "Weather there: \($0)." } ?? "Arrive \(plan.early) min early.")
    }
}

/// The "Getting there" choice, for the event editor and to-dos.
struct TravelChoice: View {
    @Binding var mode: TravelMode
    @State private var planner = TravelPlanner.shared

    var body: some View {
        PilotSegments(selection: $mode, options: TravelMode.allCases.map { m -> (TravelMode, String) in
            (m, m == .usual ? "Usual" : (m == .none ? "None" : m.label))
        })
        .fixedSize()
        .help("Usual: \(planner.usual.label) (Settings → Travel). None: you're not going anywhere for this one.")
    }
}

/// To-do field: where it is and how you'll get there.
struct TodoTravelRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem
    @State private var planner = TravelPlanner.shared

    var body: some View {
        TodoFieldRow {
            Label("Where", systemImage: "mappin.and.ellipse")
        } controls: {
            TextField("", text: $todo.locationText, prompt: Text("Address or place (optional)"))
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 160)
                .onSubmit { model.save(); Task { await planner.update(model) } }
            if !todo.locationText.isEmpty {
                Menu {
                    ForEach(TravelMode.allCases) { m in
                        Button(m == .usual ? "Usual (\(planner.usual.label))" : m.label) {
                            todo.travel = m; model.save(); Task { await planner.update(model) }
                        }
                    }
                } label: {
                    Label(todo.travel == .usual ? planner.usual.label : todo.travel.label, systemImage: (todo.travel == .usual ? planner.usual : todo.travel).icon)
                }
                .fixedSize()
            }
        }
        .onDisappear { model.save() }
        if let p = planner.plan(for: todo) {
            LeaveLabel(plan: p).font(.caption).padding(.leading, 20)
        } else if !todo.locationText.isEmpty, let why = planner.problem(for: todo) {
            Text(why).font(.caption).foregroundStyle(.secondary).padding(.leading, 20)
        } else if !todo.locationText.isEmpty, todo.blockStart == nil && todo.dueDate == nil {
            Text("Give it a due date or block time for it, and Pilot Mail will say when to leave.")
                .font(.caption).foregroundStyle(.secondary).padding(.leading, 20)
        }
    }
}

/// Settings → Travel.
struct TravelSettings: View {
    @State private var planner = TravelPlanner.shared

    var body: some View {
        @Bindable var planner = planner
        Form {
            Section("When to leave") {
                Toggle("Tell me when to leave for events and to-dos with a place", isOn: $planner.enabled)
                Text("A nudge 10 minutes before, then “Time to leave”. The leave time also shows in the calendar list and the menu bar. Travel times come from Apple Maps, using typical traffic for that time and live traffic in the last hour.")
                    .font(.caption).foregroundStyle(.secondary)
                LabeledContent("Usually I") {
                    PilotSegments(selection: $planner.usual, options: [(TravelMode.drive, "Drive"), (.transit, "Take transit"), (.walk, "Walk")])
                        .fixedSize()
                }
                Text("Each event and to-do can have its own: the event editor and the to-do's Where field have a choice.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Arrive early by", selection: $planner.early) {
                    ForEach([0, 5, 10, 15, 20, 30], id: \.self) { Text($0 == 0 ? "On time" : "\($0) minutes").tag($0) }
                }
                Toggle("Weather tips (rain, snow, cold, heat, wind)", isOn: $planner.weatherOn)
                Text("From Open-Meteo, free and without an account. Rain adds 5 minutes to a drive, snow 10.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Starting point") {
                Text("Trips start from where this Mac is. The first time, macOS asks whether Pilot Mail may use your location.")
                    .font(.caption).foregroundStyle(.secondary)
                if HereFinder.shared.denied {
                    Text("Location is off for Pilot Mail. Turn it on in System Settings → Privacy & Security → Location Services, or use the address below.")
                        .font(.caption).foregroundStyle(.orange)
                }
                TextField("If location is off, start from", text: $planner.homeAddress, prompt: Text("Home address (optional)"))
            }
        }
        .formStyle(.grouped)
    }
}
