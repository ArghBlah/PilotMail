import SwiftUI
import AppKit

/// The shape of your day: morning and evening check-ins, today's picks, and heads-ups before meetings.
/// Checks once a minute while Pilot Mail is running. (8.5: was every 20 seconds.)
@MainActor @Observable
final class DayRhythm {
    static let shared = DayRhythm()

    enum CheckIn: String, Identifiable { case morning, evening; var id: String { rawValue } }
    var active: CheckIn?                 // shows the check-in sheet in the main window

    /// Up to 3 to-dos you picked for today (cleared automatically the next day).
    private(set) var pickIDs: [String] = []
    private var pickDay = ""

    private var warned: Set<String> = []   // "eventID|10" so each warning is sent once
    private var loop: Task<Void, Never>?
    /// (5.5) Briefings being written ahead of their check-in, and when that started.
    @ObservationIgnored private var preparing: [String: Date] = [:]

    private var d: UserDefaults { .standard }
    var morningOn: Bool { d.object(forKey: "morningCheckIn") as? Bool ?? true }
    var eveningOn: Bool { d.object(forKey: "eveningCheckIn") as? Bool ?? true }
    var morningMinutes: Int { d.object(forKey: "morningMinutes") as? Int ?? 9 * 60 }
    var eveningMinutes: Int { d.object(forKey: "eveningMinutes") as? Int ?? 17 * 60 + 30 }
    var weekdaysOnly: Bool { d.object(forKey: "checkInWeekdaysOnly") as? Bool ?? true }
    var warningsOn: Bool { d.object(forKey: "transitionWarnings") as? Bool ?? true }
    var warningLeads: [Int] {
        let raw = d.string(forKey: "warningLeads") ?? "10,2"
        return raw.split(separator: ",").compactMap { Int($0) }.sorted(by: >)
    }

    private init() {
        pickDay = d.string(forKey: "todayPicksDay") ?? ""
        pickIDs = d.stringArray(forKey: "todayPicks") ?? []
        if pickDay != Self.dayKey() { pickIDs = [] }
    }

    nonisolated static func dayKey(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return "\(c.year!)-\(c.month!)-\(c.day!)"
    }

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8), tolerance: .seconds(2))   // let mail and calendars load first
            while !Task.isCancelled {
                self?.check()
                try? await Task.sleep(for: .seconds(60), tolerance: .seconds(5))      // (8.5) once a minute (was every 20 s): plenty for check-ins and warnings
            }
        }
    }

    // MARK: Today's picks

    /// Today's pick IDs (yesterday's picks don't count). Read-only, so it's safe to use while drawing views.
    private var currentIDs: [String] { pickDay == Self.dayKey() ? pickIDs : [] }

    var picks: [TodoItem] {
        currentIDs.compactMap { AppModel.shared.todo(id: $0) }.filter(\.isLive)
    }

    func isPicked(_ id: String) -> Bool { currentIDs.contains(id) }

    func togglePick(_ id: String) {
        refreshDay()
        if let i = pickIDs.firstIndex(of: id) { pickIDs.remove(at: i) }
        else if pickIDs.count < 3 { pickIDs.append(id) }
        save()
    }

    private func refreshDay() {
        let today = Self.dayKey()
        if pickDay != today { pickDay = today; pickIDs = []; save() }
    }

    private func save() {
        d.set(pickIDs, forKey: "todayPicks")
        d.set(pickDay, forKey: "todayPicksDay")
    }

    // MARK: The every-20-seconds check

    private func check() {
        prepareAhead()
        checkIns()
        if warningsOn { transitionWarnings() }
        RoutineStore.shared.tick(model: AppModel.shared)
        EnergyNow.shared.newDayCheck()
    }

    /// The most recent time a check-in was due (today's if its time has passed, otherwise the day before),
    /// skipping weekends if you chose weekdays only. nil if it's not due yet.
    private func lastDue(minutes: Int, maxDaysBack: Int) -> Date? {
        let cal = Calendar.current
        let now = Date()
        for back in 0...maxDaysBack {
            guard let day = cal.date(byAdding: .day, value: -back, to: cal.startOfDay(for: now)),
                  let at = cal.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: day) else { continue }
            let weekday = cal.component(.weekday, from: day)      // 1 = Sunday, 7 = Saturday
            if weekdaysOnly && (weekday == 1 || weekday == 7) { continue }
            if at <= now { return at }
        }
        return nil
    }

    /// Shows a check-in at the first chance after its time, even if the Mac was off or asleep then.
    /// - A missed evening check-in still shows the next morning (as "yesterday's" wrap-up), then the morning one.
    /// - If you only open the app after the evening time, just the evening one shows: planning a day that's over
    ///   wouldn't help.
    private func checkIns() {
        guard active == nil, !PilotFocus.shared.isRunning else { return }   // never interrupt a focus stretch
        let now = Date()
        let cal = Calendar.current
        // Morning only counts for today. Evening can be from yesterday (up to the next morning check-in).
        let morning = morningOn ? lastDue(minutes: morningMinutes, maxDaysBack: 0) : nil
        var evening = eveningOn ? lastDue(minutes: eveningMinutes, maxDaysBack: 1) : nil
        if let e = evening, now.timeIntervalSince(e) > 20 * 3600 { evening = nil }   // too long ago to be useful
        let morningDue = morning.map { d.string(forKey: "morningShown") != Self.dayKey($0) } ?? false
        let eveningDue = evening.map { d.string(forKey: "eveningShown") != Self.dayKey($0) } ?? false

        // First run after this update: don't dig up yesterday's evening.
        if d.object(forKey: "checkInsStarted") == nil {
            d.set(true, forKey: "checkInsStarted")
            if let e = evening, !cal.isDateInToday(e) { d.set(Self.dayKey(e), forKey: "eveningShown") }
            return checkIns()
        }

        if eveningDue, let e = evening, !morningDue || e < morning! {
            guard briefReady(.evening, day: e) else { return }   // (5.5) opens once its briefing is written
            // The evening one is the older of the two (yesterday's), or the only one: show it first.
            d.set(Self.dayKey(e), forKey: "eveningShown")
            if let m = morning, m < e { d.set(Self.dayKey(m), forKey: "morningShown") }   // today's morning has passed too
            show(.evening, lookingBackOn: e)
            Notifier.now(title: cal.isDateInToday(e) ? "Time to wrap up" : "Wrap up yesterday",
                         body: "See what you got done, and park the rest.", level: .normal, group: .day)
        } else if morningDue, let m = morning {
            if eveningDue, let e = evening, e < m {
                return   // shown above first; the morning one follows once that's closed
            }
            if let e = evening, e > m { d.set(Self.dayKey(m), forKey: "morningShown"); return }
            guard briefReady(.morning, day: m) else { return }   // (5.5) opens once its briefing is written
            d.set(Self.dayKey(m), forKey: "morningShown")
            show(.morning)
            Notifier.now(title: "Good morning", body: "Two minutes to plan your day: pick up to three things.", level: .normal, group: .day)
        }
    }

    // MARK: Briefings written ahead (5.5)

    /// True when the check-in's briefing is written (or after a minute of trying, so a slow Mac never
    /// holds the check-in back). Starts writing it if it isn't yet; the check-in opens as soon as it's done.
    private func briefReady(_ kind: BriefKind, day: Date) -> Bool {
        if DayBriefCache.saved(kind, day: day) != nil { return true }
        let key = DayBriefCache.key(kind, day)
        if let started = preparing[key] { return Date().timeIntervalSince(started) > 60 }
        preparing[key] = Date()
        Task { [weak self] in
            _ = await DayBriefCache.make(kind, day: day, model: AppModel.shared)
            self?.preparing[key] = nil
            self?.checkIns()          // open it now, not at the next 20-second check
        }
        return false
    }

    /// Up to 10 minutes before a check-in, its briefing gets written.
    private func prepareAhead() {
        let cal = Calendar.current
        let now = Date()
        let weekday = cal.component(.weekday, from: now)
        if weekdaysOnly && (weekday == 1 || weekday == 7) { return }
        for (kind, on, minutes) in [(BriefKind.morning, morningOn, morningMinutes), (BriefKind.evening, eveningOn, eveningMinutes)] where on {
            guard let at = cal.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: now) else { continue }
            let lead = at.timeIntervalSince(now)
            if lead > 0 && lead <= 10 * 60 { _ = briefReady(kind, day: now) }
        }
    }

    /// Which day the evening check-in is looking back on (today, or yesterday if it was missed).
    var eveningDay = Calendar.current.startOfDay(for: Date())

    /// Today's picks, or the picks from a given day (for yesterday's wrap-up).
    func picks(on day: Date) -> [TodoItem] {
        let ids = pickDay == Self.dayKey(day) ? pickIDs : []
        return ids.compactMap { AppModel.shared.todo(id: $0) }.filter(\.isLive)
    }

    func unpick(_ id: String) {
        pickIDs.removeAll { $0 == id }
        save()
    }

    func show(_ c: CheckIn, lookingBackOn day: Date = Date()) {
        if c == .evening { eveningDay = Calendar.current.startOfDay(for: day) }
        active = c
        PilotFocus.shared.isOpen = false
    }

    /// "Standup in 10 minutes": a nudge to wrap up before the next thing starts.
    private func transitionWarnings() {
        let now = Date()
        let leads = warningLeads
        guard let maxLead = leads.first else { return }
        let model = AppModel.shared
        // Routines get their own reminders (habits) or none (time blocks), so skip them here.
        for ev in model.events where !ev.allDay && !model.isCompleted(ev) && !RoutineStore.shared.isRoutine(ev) {
            let left = ev.start.timeIntervalSince(now)
            guard left > 0, left <= Double(maxLead * 60) + 30 else { continue }
            let crossed = leads.filter { left <= Double($0 * 60) + 30 }
            guard let lead = crossed.min(), !warned.contains("\(ev.id)|\(lead)") else { continue }
            for l in crossed { warned.insert("\(ev.id)|\(l)") }
            let mins = max(1, Int((left / 60).rounded()))
            var body = mins <= 2 ? "Starting now-ish. Time to switch." : "Good moment to wrap up what you're doing."
            if PilotFocus.shared.isActive && !PilotFocus.shared.phase.isBreak {
                body += " Jot down where you are in “\(PilotFocus.shared.timerTitle)” first."
            }
            Notifier.now(title: "\(ev.title) in \(mins) min", body: body, level: .urgent, group: .calendar)
            NSSound(named: "Tink")?.play()
        }
        if warned.count > 400 { warned.removeAll() }
    }
}

// MARK: - Rescheduling, gently

extension AppModel {
    /// To-dos due before today that aren't done, oldest first.
    var needsNewDate: [TodoItem] {
        liveTodos.filter(\.needsNewDate).sorted { ($0.dueDate ?? .distantPast) < ($1.dueDate ?? .distantPast) }
    }

    /// Moves a to-do to a new day, keeping its time of day (or 5 PM if that has already passed today).
    func reschedule(_ t: TodoItem, daysFromToday: Int) {
        let cal = Calendar.current
        let day = cal.date(byAdding: .day, value: daysFromToday, to: cal.startOfDay(for: Date()))!
        let old = t.dueDate ?? cal.date(bySettingHour: 17, minute: 0, second: 0, of: day)!
        var new = cal.date(bySettingHour: cal.component(.hour, from: old), minute: cal.component(.minute, from: old), second: 0, of: day)!
        if new < Date() { new = max(cal.date(bySettingHour: 17, minute: 0, second: 0, of: day)!, Date().addingTimeInterval(3600)) }
        reschedule(t, to: new)
    }

    func reschedule(_ t: TodoItem, to date: Date?) {
        t.dueDate = date
        save()
        scheduleTodo(t)
    }

    /// Days until next Monday (7 if today is Monday).
    static var daysToNextMonday: Int {
        let w = Calendar.current.component(.weekday, from: Date())   // 1 = Sunday
        let n = (9 - w) % 7
        return n == 0 ? 7 : n
    }
}

/// One to-do that needs a new date, with quick choices. Nothing here is red: it's just a decision to make.
struct RescheduleRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem
    @State private var picking = false
    @State private var custom = QuickTimes.morning(daysAhead: 1)

    var body: some View {
        // Side by side when there's room; buttons under the title in a narrow window.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { title; Spacer(minLength: 8); buttons }
            VStack(alignment: .leading, spacing: 4) { title; HStack(spacing: 6) { buttons } }
        }
        .padding(.vertical, 3)
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(todo.title).lineLimit(2)
            if let d = todo.dueDate {
                Text("Was planned for \(d.formatted(.dateTime.weekday(.wide).month().day()))")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        Group {
            Button("Today") { model.reschedule(todo, daysFromToday: 0) }
            Button("Tomorrow") { model.reschedule(todo, daysFromToday: 1) }
            Button("Next week") { model.reschedule(todo, daysFromToday: AppModel.daysToNextMonday) }
            Button("Pick…") { picking = true }
                .popover(isPresented: $picking) {
                    DatePicker("", selection: Binding(
                        get: { custom },
                        set: { day in
                            // Clicking a day sets it and closes the calendar (the to-do then leaves this card).
                            picking = false
                            let target = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: day) ?? day
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { model.reschedule(todo, to: target) }
                        }), displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .labelsHidden()
                        .padding(10)
                }
            Menu {
                Button("No date (someday)") { model.reschedule(todo, to: nil) }
                Button("Done already") { model.toggleDone(todo) }
                Button("Let it go (move to Recently Deleted)") { model.deleteTodo(todo) }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .fixedSize()
        }
        .controlSize(.small)
        .fixedSize()
    }
}

/// The calm card at the top of To-dos.
struct NeedsNewDateCard: View {
    @Environment(AppModel.self) private var model
    let items: [TodoItem]
    @AppStorage("needsDateOpen") private var open = true

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Button { withAnimation(.easeOut(duration: 0.15)) { open.toggle() } } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right").font(.caption.bold()).rotationEffect(.degrees(open ? 90 : 0))
                        Image(systemName: "calendar.badge.clock").foregroundStyle(.brown)
                        Text("\(items.count) need\(items.count == 1 ? "s" : "") a new date").fontWeight(.semibold)
                        Text("No rush. Plans change; just pick when.").foregroundStyle(.secondary)
                        Spacer()
                        if open && items.count > 1 {
                            Menu("Move all") {
                                Button("All to today") { for t in items { model.reschedule(t, daysFromToday: 0) } }
                                Button("All to tomorrow") { for t in items { model.reschedule(t, daysFromToday: 1) } }
                                Button("All to next week") { for t in items { model.reschedule(t, daysFromToday: AppModel.daysToNextMonday) } }
                                Button("All to no date") { for t in items { model.reschedule(t, to: nil) } }
                            }
                            .controlSize(.small)
                            .fixedSize()
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                if open {
                    ForEach(items) { t in RescheduleRow(todo: t) }
                        .padding(.leading, 18)
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .background(Color.brown.opacity(0.08))
        }
    }
}

// MARK: - Check-in sheets

struct CheckInSheet: View {
    let kind: DayRhythm.CheckIn
    var body: some View {
        switch kind {
        case .morning: MorningCheckIn()
        case .evening: EveningCheckIn()
        }
    }
}

struct MorningCheckIn: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var rhythm = DayRhythm.shared
    @State private var newTodo = ""
    @AppStorage(DashboardTiles.key) private var tiles = false

    var body: some View {
        let todayEvents = model.events.filter { Calendar.current.isDateInToday($0.start) && !$0.allDay && !RoutineStore.shared.isRoutine($0) }
        let booked = todayEvents.reduce(0.0) { $0 + $1.end.timeIntervalSince($1.start) }
        let candidates = model.focusQueue().prefix(12)
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) { Text("Good morning").font(.largeTitle.bold()); DayPhaseIcon(phase: .dawn).font(.title) }
                Text(Date().formatted(.dateTime.weekday(.wide).month(.wide).day())).foregroundStyle(.secondary)
            }

            if tiles {
                ScrollView { tileBody(todayEvents: todayEvents, booked: booked, candidates: Array(candidates)) }
            } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    DayBriefCard(kind: .morning)

                    // How you feel (it reorders the picks below)
                    VStack(alignment: .leading, spacing: 6) {
                        Label("How's your energy this morning?", systemImage: "bolt").font(.headline)
                        EnergyBar()
                    }

                    // Calendar
                    VStack(alignment: .leading, spacing: 6) {
                        Label(todayEvents.isEmpty ? "Nothing on your calendar today" :
                                "\(todayEvents.count) event\(todayEvents.count == 1 ? "" : "s") · \(duration(booked)) booked",
                              systemImage: "calendar").font(.headline)
                        ForEach(todayEvents.prefix(8)) { e in
                            HStack {
                                Text(e.start.formatted(date: .omitted, time: .shortened)).monospacedDigit()
                                    .foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
                                Text(e.title).lineLimit(1)
                            }
                            .font(.callout)
                        }
                    }

                    // Routines
                    let routinesToday = RoutineStore.shared.occurrences(on: Date(), model: model)
                    if !routinesToday.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Today's routines", systemImage: "repeat.circle.fill").font(.headline).foregroundStyle(.purple)
                            WrapLayout(spacing: 6) { ForEach(routinesToday) { RoutineChip(occurrence: $0) } }
                        }
                    }


                    // Needs a new date
                    let late = model.needsNewDate
                    if !late.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("\(late.count) from earlier need\(late.count == 1 ? "s" : "") a new date", systemImage: "calendar.badge.clock")
                                .font(.headline).foregroundStyle(.brown)
                            ForEach(late.prefix(5)) { t in RescheduleRow(todo: t) }
                            if late.count > 5 { Text("…and \(late.count - 5) more in To-dos.").font(.caption).foregroundStyle(.secondary) }
                        }
                    }

                    // Picks
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Pick up to 3 things for today", systemImage: "sun.max.fill").font(.headline).foregroundStyle(.orange)
                        Text("Just three. Everything else can wait. Focus mode will start with these.")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(Array(candidates)) { t in
                            let on = rhythm.isPicked(t.id)
                            Button { rhythm.togglePick(t.id) } label: {
                                HStack {
                                    Image(systemName: on ? "sun.max.fill" : "circle").foregroundStyle(on ? .orange : .secondary)
                                    Text(t.title).lineLimit(1)
                                    Spacer()
                                    if let p = model.plannedMinutes(t) { Text("~\(estimateText(p))").font(.caption).foregroundStyle(.purple) }
                                    if let d = t.dueDate { Text(model.dayTitle(d)).font(.caption).foregroundStyle(.secondary) }
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(!on && rhythm.picks.count >= 3)
                        }
                        HStack {
                            Image(systemName: "plus").foregroundStyle(.secondary)
                            TextField("Something new for today…", text: $newTodo)
                                .textFieldStyle(.plain)
                                .onSubmit {
                                    let s = newTodo.trimmingCharacters(in: .whitespaces)
                                    guard !s.isEmpty else { return }
                                    let t = model.addTodo(title: s, due: Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: Date()))
                                    if rhythm.picks.count < 3 { rhythm.togglePick(t.id) }
                                    newTodo = ""
                                }
                        }
                        .font(.callout)
                        DayFitBanner().clipShape(RoundedRectangle(cornerRadius: 8))
                        StalledProjectsCard(compact: true).clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                }
            }

            }
            HStack {
                Text("\(rhythm.picks.count) of 3 picked").foregroundStyle(.secondary)
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button {
                    let first = rhythm.picks.first
                    dismiss()
                    PilotFocus.shared.open(.todo, todo: first)
                } label: { Label("Start on the first one", systemImage: "scope") }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(rhythm.picks.isEmpty)
            }
        }
        .padding(24)
        .frame(width: tiles ? 880 : 560, height: tiles ? 660 : 640)
        .daySkyBackground(.dawn)        // a soft sunrise behind the morning check-in
    }

    // MARK: Tiles (Settings → Appearance → Dashboard tiles)

    /// The same check-in as a dashboard: the day at a glance on the left, your three picks on the right.
    private func tileBody(todayEvents: [CalEvent], booked: TimeInterval, candidates: [TodoItem]) -> some View {
        let routinesToday = RoutineStore.shared.occurrences(on: Date(), model: model)
        let late = model.needsNewDate
        return HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 12) {
                DashTile(title: "Your day in brief", symbol: "text.quote", tint: .orange) { DayBriefCard(kind: .morning) }
                HStack(alignment: .top, spacing: 12) {
                    DashTile(title: "Energy", symbol: "bolt.fill", tint: .yellow) { EnergyBar(compact: true) }
                    DashTile(title: todayEvents.isEmpty ? "Calendar is clear" : "\(todayEvents.count) event\(todayEvents.count == 1 ? "" : "s")",
                             symbol: "calendar", tint: .red) {
                        if todayEvents.isEmpty {
                            Text("Nothing booked today.").font(.callout).foregroundStyle(.secondary)
                        } else {
                            Text("\(duration(booked)) booked").font(.caption).foregroundStyle(.secondary)
                            ForEach(todayEvents.prefix(5)) { e in
                                HStack(spacing: 6) {
                                    Text(e.start.formatted(date: .omitted, time: .shortened)).monospacedDigit().foregroundStyle(.secondary)
                                    Text(e.title).lineLimit(1)
                                }
                                .font(.caption)
                            }
                            if todayEvents.count > 5 { Text("+\(todayEvents.count - 5) more").font(.caption2).foregroundStyle(.secondary) }
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if !routinesToday.isEmpty {
                    DashTile(title: "Today's routines", symbol: "repeat.circle.fill", tint: .purple) {
                        WrapLayout(spacing: 6) { ForEach(routinesToday) { RoutineChip(occurrence: $0) } }
                    }
                }
                if !late.isEmpty {
                    DashTile(title: "\(late.count) need\(late.count == 1 ? "s" : "") a new date", symbol: "calendar.badge.clock", tint: .brown) {
                        ForEach(late.prefix(4)) { t in RescheduleRow(todo: t) }
                        if late.count > 4 { Text("…and \(late.count - 4) more in To-dos.").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            .frame(maxWidth: .infinity)

            VStack(spacing: 12) {
                DashTile(title: "Pick up to 3 for today", symbol: "sun.max.fill", tint: .orange) {
                    Text("Just three. Everything else can wait.").font(.caption).foregroundStyle(.secondary)
                    pickList(candidates)
                }
                DayFitBanner().clipShape(RoundedRectangle(cornerRadius: 12))
                StalledProjectsCard(compact: true).clipShape(RoundedRectangle(cornerRadius: 12))
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.bottom, 4)
    }

    @ViewBuilder private func pickList(_ candidates: [TodoItem]) -> some View {
        ForEach(candidates) { t in
            let on = rhythm.isPicked(t.id)
            Button { withPilotAnimation { rhythm.togglePick(t.id) } } label: {
                HStack {
                    Image(systemName: on ? "sun.max.fill" : "circle").foregroundStyle(on ? .orange : .secondary)
                        .pilotBounce(on)
                    Text(t.title).lineLimit(1)
                    Spacer()
                    if let p = model.plannedMinutes(t) { Text("~\(estimateText(p))").font(.caption).foregroundStyle(.purple) }
                    if let d = t.dueDate { Text(model.dayTitle(d)).font(.caption).foregroundStyle(.secondary) }
                }
                .padding(.vertical, 3).padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(on ? Color.orange.opacity(0.14) : .clear))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!on && rhythm.picks.count >= 3)
        }
        HStack {
            Image(systemName: "plus").foregroundStyle(.secondary)
            TextField("Something new for today…", text: $newTodo)
                .textFieldStyle(.plain)
                .onSubmit {
                    let s = newTodo.trimmingCharacters(in: .whitespaces)
                    guard !s.isEmpty else { return }
                    let t = model.addTodo(title: s, due: Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: Date()))
                    if rhythm.picks.count < 3 { rhythm.togglePick(t.id) }
                    newTodo = ""
                }
        }
        .font(.callout)
        .padding(.horizontal, 6)
    }
}

struct EveningCheckIn: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var rhythm = DayRhythm.shared
    @State private var notes: [String: String] = [:]

    var body: some View {
        let day = rhythm.eveningDay
        let isToday = Calendar.current.isDateInToday(day)
        let unfinished = rhythm.picks(on: day).filter { !$0.done }
        // The next working day: tomorrow for tonight's wrap-up, today for a missed one from yesterday.
        let nextDay = Calendar.current.date(byAdding: .day, value: 1, to: day)!
        let tomorrow = model.events.filter { Calendar.current.isDate($0.start, inSameDayAs: nextDay) && !$0.allDay }
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 10) {
                    Text(isToday ? (model.doneToday.isEmpty ? "Day's end" : "Nice work today") : "Yesterday's wrap-up").font(.largeTitle.bold())
                    DayPhaseIcon(phase: .dusk).font(.title)
                }
                Text(isToday ? "Look back, then put the rest down for the night." : "You missed this last night, so here it is now. Quick look back, then on to today.").foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    DayBriefCard(kind: .evening, day: day)
                    DoneTodayList(day: day)

                    if !unfinished.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(isToday ? "Still open from today's picks" : "Still open from yesterday's picks", systemImage: "sun.haze").font(.headline).foregroundStyle(.orange)
                            Text("That's normal. Give each a new day, and a note for future you if it helps.")
                                .font(.caption).foregroundStyle(.secondary)
                            ForEach(unfinished) { t in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(t.title).lineLimit(2)
                                        Spacer()
                                        Group {
                                            Button(isToday ? "Tomorrow" : "Today") { model.reschedule(t, daysFromToday: isToday ? 1 : 0); rhythm.unpick(t.id) }
                                            Button("Next week") { model.reschedule(t, daysFromToday: AppModel.daysToNextMonday); rhythm.unpick(t.id) }
                                            Button("No date") { model.reschedule(t, to: nil); rhythm.unpick(t.id) }
                                        }
                                        .controlSize(.small)
                                    }
                                    TextField("Where was I? The next step…", text: Binding(
                                        get: { notes[t.id] ?? t.resumeNote },
                                        set: { notes[t.id] = $0 }))
                                        .textFieldStyle(.roundedBorder)
                                        .font(.callout)
                                }
                            }
                        }
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Label(tomorrow.isEmpty ? "Nothing on your calendar \(isToday ? "tomorrow" : "today")" : "\(isToday ? "Tomorrow" : "Today"): \(tomorrow.count) event\(tomorrow.count == 1 ? "" : "s")",
                              systemImage: "calendar").font(.headline)
                        if let first = tomorrow.first {
                            Text("First up: **\(first.title)** at \(first.start.formatted(date: .omitted, time: .shortened))").font(.callout)
                        }
                    }
                }
            }
            HStack {
                Spacer()
                Button("Close the day") {
                    for (id, n) in notes {
                        let s = n.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !s.isEmpty, let t = model.todo(id: id) { t.resumeNote = s; t.resumeNoteAt = Date() }
                    }
                    model.save()
                    if PilotFocus.shared.isActive { PilotFocus.shared.stop(record: true); PilotFocus.shared.askResumeFor = nil }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 560, height: 640)
        .daySkyBackground(.dusk)        // dusk tones for the evening wrap-up
    }
}

// MARK: - Settings → Day

struct DaySettings: View {
    @AppStorage("showMenuBar") private var showMenuBar = true
    @AppStorage("morningCheckIn") private var morningOn = true
    @AppStorage("eveningCheckIn") private var eveningOn = true
    @AppStorage("morningMinutes") private var morningMinutes = 9 * 60
    @AppStorage("eveningMinutes") private var eveningMinutes = 17 * 60 + 30
    @AppStorage("checkInWeekdaysOnly") private var weekdaysOnly = true
    @AppStorage("transitionWarnings") private var warningsOn = true
    @AppStorage("warningLeads") private var leadsRaw = "10,2"

    var body: some View {
        Form {
            Section("Menu bar") {
                Toggle("Show Pilot Mail in the menu bar", isOn: $showMenuBar)
                Text("Shows your timer or next meeting in the menu bar, and opens a small window with your one thing, today's picks and a quick add box.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Check-ins") {
                Toggle("Morning check-in", isOn: $morningOn)
                if morningOn { timeRow("Morning at", $morningMinutes) }
                Toggle("Evening check-in", isOn: $eveningOn)
                if eveningOn { timeRow("Evening at", $eveningMinutes) }
                Toggle("Weekdays only", isOn: $weekdaysOnly)
                Text("Morning: see today's calendar, give late to-dos a new date, and pick up to three things. Evening: see what you got done and park the rest. Check-ins wait until a running focus timer ends. If your Mac was off or asleep at check-in time, it shows the next time Pilot Mail is running (a missed evening one shows the next morning, before the morning one). For that, turn on “Open Pilot Mail when I log in” in Settings → Capture. You can also open either one any time from the Day menu or the menu bar.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Heads-ups before events") {
                Toggle("Warn me before calendar events start", isOn: $warningsOn)
                if warningsOn {
                    HStack {
                        Text("Warn me")
                        ForEach([15, 10, 5, 2], id: \.self) { m in
                            Toggle("\(m) min", isOn: leadBinding(m)).toggleStyle(.checkbox)
                        }
                        Text("before")
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func timeRow(_ label: String, _ minutes: Binding<Int>) -> some View {
        DatePicker(label, selection: Binding(
            get: { Calendar.current.date(bySettingHour: minutes.wrappedValue / 60, minute: minutes.wrappedValue % 60, second: 0, of: Date())! },
            set: { let c = Calendar.current.dateComponents([.hour, .minute], from: $0); minutes.wrappedValue = c.hour! * 60 + c.minute! }),
                   displayedComponents: .hourAndMinute)
    }

    private func leadBinding(_ m: Int) -> Binding<Bool> {
        Binding(
            get: { leadsRaw.split(separator: ",").compactMap { Int($0) }.contains(m) },
            set: { on in
                var set = Set(leadsRaw.split(separator: ",").compactMap { Int($0) })
                if on { set.insert(m) } else { set.remove(m) }
                leadsRaw = set.sorted(by: >).map(String.init).joined(separator: ",")
            })
    }
}
