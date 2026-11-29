import SwiftUI
import AppKit

/// One stretch of focused time, kept for the Done today list (and, later, learning time estimates).
struct FocusRecord: Codable, Identifiable, Hashable {
    var id = UUID().uuidString
    let start: Date
    let end: Date
    let todoID: String?
    let title: String
    var note: String = ""
    var minutes: Double { end.timeIntervalSince(start) / 60 }
}

enum TimerPhase: String { case focus, shortBreak, longBreak
    var label: String { ["focus": "Focus", "shortBreak": "Short break", "longBreak": "Long break"][rawValue]! }
    var isBreak: Bool { self != .focus }
}

/// Focus mode and its timer. One shared copy, so the toolbar pill and the focus screen always agree.
@MainActor @Observable
final class PilotFocus {
    static let shared = PilotFocus()

    // MARK: Focus mode
    var isOpen = false
    var mode: FocusMode = .todo
    var currentTodoID: String?          // the "one thing"
    var skipped: Set<String> = []       // "Not now" for this sitting
    var skippedEmails: Set<String> = []
    var askResumeFor: String?           // shows the "Where was I?" box for this to-do
    var finishedStretch: FocusRecord?   // shows "What did you get done?" after a focus stretch

    enum FocusMode: String, CaseIterable, Identifiable { case todo = "One to-do", email = "Emails to reply to"
        var id: String { rawValue }
    }

    // MARK: Timer
    var phase: TimerPhase = .focus
    var endsAt: Date?                   // running
    var pausedLeft: TimeInterval?       // paused
    var length: TimeInterval = 25 * 60
    var round = 1                       // which focus round (Pomodoro)
    var timerTodoID: String?
    var timerTitle = ""
    private var stretchStart: Date?
    private var focusedSoFar: TimeInterval = 0   // in this stretch, not counting pauses
    private var ticker: Task<Void, Never>?

    private(set) var records: [FocusRecord] = {
        guard let d = UserDefaults.standard.data(forKey: "focusRecords"),
              let r = try? JSONDecoder().decode([FocusRecord].self, from: d) else { return [] }
        return r
    }()

    var isRunning: Bool { endsAt != nil }
    var isActive: Bool { endsAt != nil || pausedLeft != nil }

    func remaining(at now: Date = Date()) -> TimeInterval {
        if let endsAt { return max(0, endsAt.timeIntervalSince(now)) }
        return pausedLeft ?? length
    }

    // MARK: Settings (Settings → Focus)
    private var d: UserDefaults { .standard }
    var pomodoro: Bool { d.object(forKey: "pomodoroOn") as? Bool ?? true }
    var focusMinutes: Int { d.object(forKey: "focusMinutes") as? Int ?? 25 }
    var shortBreakMinutes: Int { d.object(forKey: "shortBreakMinutes") as? Int ?? 5 }
    var longBreakMinutes: Int { d.object(forKey: "longBreakMinutes") as? Int ?? 15 }
    var roundsBeforeLong: Int { d.object(forKey: "roundsBeforeLong") as? Int ?? 4 }
    var autoStartBreaks: Bool { d.object(forKey: "autoStartBreaks") as? Bool ?? true }
    var soundName: String { d.string(forKey: "timerSound") ?? "Glass" }

    // MARK: Timer controls

    /// Starts a focus stretch (optionally on a to-do).
    func startFocus(minutes: Int? = nil, todo: TodoItem? = nil) {
        if isActive && !phase.isBreak {
            stop(record: true)      // save the stretch you were in…
            askResumeFor = nil      // …without asking, since you're moving straight on
        }
        phase = .focus
        timerTodoID = todo?.id
        timerTitle = todo?.title ?? "Focus"
        begin(TimeInterval((minutes ?? focusMinutes) * 60))
        stretchStart = Date()
        focusedSoFar = 0
    }

    func startBreak(long: Bool) {
        phase = long ? .longBreak : .shortBreak
        begin(TimeInterval((long ? longBreakMinutes : shortBreakMinutes) * 60))
    }

    private func begin(_ seconds: TimeInterval) {
        MenuClock.shared.wake()      // (8.5) the menu bar timer starts or stops ticking at once
        length = seconds
        pausedLeft = nil
        endsAt = Date().addingTimeInterval(seconds)
        tick()
    }

    func pause() {
        MenuClock.shared.wake()      // (8.5) the menu bar timer starts or stops ticking at once
        guard let endsAt else { return }
        if phase == .focus, let s = stretchStart { focusedSoFar += Date().timeIntervalSince(s) }
        stretchStart = nil
        pausedLeft = max(0, endsAt.timeIntervalSince(Date()))
        self.endsAt = nil
        ticker?.cancel()
    }

    func resume() {
        MenuClock.shared.wake()      // (8.5) the menu bar timer starts or stops ticking at once
        guard let left = pausedLeft else { return }
        pausedLeft = nil
        endsAt = Date().addingTimeInterval(left)
        if phase == .focus { stretchStart = Date() }
        tick()
    }

    /// Stops early. Focus time so far still counts.
    func stop(record: Bool = true) {
        MenuClock.shared.wake()      // (8.5) the menu bar timer starts or stops ticking at once
        ticker?.cancel()
        if phase == .focus && record { _ = saveStretch() }
        endsAt = nil
        pausedLeft = nil
        phase = .focus
        length = TimeInterval(focusMinutes * 60)
        // Stopping in the middle of a to-do: ask where you were.
        if record, let id = timerTodoID, let t = AppModel.shared.todos.first(where: { $0.id == id }), !t.done {
            askResumeFor = id
        }
    }

    func skipBreak() {
        ticker?.cancel()
        endsAt = nil; pausedLeft = nil
        phase = .focus
        length = TimeInterval(focusMinutes * 60)
    }

    private func tick() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self, let end = self.endsAt else { return }
                if end <= Date() { self.finish(); return }
            }
        }
    }

    private func finish() {
        NSSound(named: NSSound.Name(soundName))?.play()
        let plannedEnd = endsAt ?? Date()       // (8.6) when it was due to end, even if the Mac slept past it
        endsAt = nil
        pausedLeft = nil
        if phase == .focus {
            if let r = saveStretch(endedAt: min(plannedEnd, Date())) { finishedStretch = r }
            Notifier.now(title: "Focus time's up", body: "Nice work on “\(timerTitle)”. Time for a breather.", level: .normal, group: .focus)
            if pomodoro {
                let long = round % max(1, roundsBeforeLong) == 0
                round += 1
                if autoStartBreaks { startBreak(long: long) } else { phase = long ? .longBreak : .shortBreak; length = TimeInterval((long ? longBreakMinutes : shortBreakMinutes) * 60) }
            } else {
                length = TimeInterval(focusMinutes * 60)
            }
        } else {
            Notifier.now(title: "Break's over", body: "Ready when you are.", level: .normal, group: .focus)
            phase = .focus
            length = TimeInterval(focusMinutes * 60)
        }
    }

    /// Saves the focus time from this stretch and adds it to the to-do.
    /// (8.6) Never more than the stretch's planned length: if the Mac sleeps mid-stretch, the hours asleep
    /// don't count as focus.
    private func saveStretch(endedAt: Date = Date()) -> FocusRecord? {
        var secs = focusedSoFar
        if let s = stretchStart { secs += max(0, endedAt.timeIntervalSince(s)) }
        secs = min(secs, length)
        stretchStart = nil
        focusedSoFar = 0
        guard secs >= 60 else { return nil }   // under a minute doesn't count
        let r = FocusRecord(start: endedAt.addingTimeInterval(-secs), end: endedAt, todoID: timerTodoID, title: timerTitle)
        records.append(r)
        if let id = timerTodoID, let t = AppModel.shared.todos.first(where: { $0.id == id }) {
            t.focusSeconds += secs
            AppModel.shared.save()
        }
        persist()
        return r
    }

    func setNote(_ note: String, for recordID: String) {
        guard let i = records.firstIndex(where: { $0.id == recordID }) else { return }
        records[i].note = note
        persist()
    }

    private func persist() {
        if records.count > 2000 { records.removeFirst(records.count - 2000) }
        if let data = try? JSONEncoder().encode(records) { UserDefaults.standard.set(data, forKey: "focusRecords") }
    }

    var focusedToday: TimeInterval {
        let start = Calendar.current.startOfDay(for: Date())
        var total = records.filter { $0.end >= start }.reduce(0) { $0 + $1.end.timeIntervalSince(max($1.start, start)) }
        if phase == .focus && isActive {
            total += focusedSoFar
            if let s = stretchStart { total += min(Date().timeIntervalSince(s), length) }
        }
        return total
    }

    // MARK: Focus mode controls

    func open(_ mode: FocusMode = .todo, todo: TodoItem? = nil) {
        self.mode = mode
        if let todo { currentTodoID = todo.id; skipped.remove(todo.id) }
        isOpen = true
    }

    func close() {
        // Leaving focus with a to-do half done: ask where you were (once).
        if let id = currentTodoID, let t = AppModel.shared.todos.first(where: { $0.id == id }), !t.done,
           isActive || t.focusSeconds > 0, askResumeFor == nil {
            askResumeFor = id
        }
        isOpen = false
    }
}

// MARK: - Choosing the one thing

extension AppModel {
    /// Open to-dos in the order focus mode suggests them: overdue, due soon, reminders that have come up,
    /// high priority, and things you were in the middle of come first.
    func focusQueue(skipping: Set<String> = []) -> [TodoItem] {
        let now = Date()
        let cal = Calendar.current
        let endOfToday = cal.date(byAdding: .day, value: 1, to: cal.startOfDay(for: now))!
        func score(_ t: TodoItem) -> Double {
            var s = 0.0
            if let d = t.dueDate {
                if t.needsNewDate { s += 25 }          // from an earlier day: offered for a new date, not pushed
                else if d < now { s += 100 }
                else if d < endOfToday { s += 70 }
                else if d < now.addingTimeInterval(3 * 86_400) { s += 35 }
                else { s += 10 }
            }
            if let r = t.remindAt, r <= now { s += 40 }
            s += [0, 12, 40][t.priorityRaw.clamped(0, 2)]
            if !t.resumeNote.isEmpty { s += 15 }     // you were in the middle of it
            if DayRhythm.shared.isPicked(t.id) { s += 150 }   // you picked it for today
            s += EnergyNow.shared.score(t)             // suits how you feel and where you are
            s += min(10, now.timeIntervalSince(t.createdAt) / 86_400)   // slowly rises with age
            return s
        }
        return liveTodos.filter { !$0.done && !skipping.contains($0.id) }
            .sorted { a, b in
                let sa = score(a), sb = score(b)
                if sa != sb { return sa > sb }
                return (a.dueDate ?? .distantFuture, a.createdAt) < (b.dueDate ?? .distantFuture, b.createdAt)
            }
    }

    /// Emails for "reply one by one": Set Aside first (oldest first), then inbox emails with open to-dos.
    func focusEmails(skipping: Set<String> = []) -> [Conversation] {
        let included = Set(includedAccounts.map(\.email))
        let aside = conversations(from: setAsideThreads.filter { included.contains($0.account) }).sorted { $0.date < $1.date }
        let withTodos = conversations(from: inboxThreads.filter { included.contains($0.account) })
            .filter { !openTodos(for: $0.id).isEmpty }
            .sorted { $0.date < $1.date }
        var seen = Set<String>()
        return (aside + withTodos).filter { !skipping.contains($0.id) && seen.insert($0.id).inserted }
    }

    /// The next timed event today or later.
    var nextEvent: CalEvent? {
        let now = Date()
        // `events` is kept in start-time order, so jump straight past everything that has already started.
        var lo = 0, hi = events.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if events[mid].start > now { hi = mid } else { lo = mid + 1 }
        }
        return events[lo...].first { !$0.allDay && !isCompleted($0) && !RoutineStore.shared.isRoutine($0) }
    }

    /// The event happening right now, if any.
    var currentEvent: CalEvent? {
        let now = Date()
        return events.filter { !$0.allDay && $0.start <= now && $0.end > now && !RoutineStore.shared.isRoutine($0) }
            .min { $0.end < $1.end }
    }

    func todo(id: String?) -> TodoItem? {
        guard let id else { return nil }
        return todos.first { $0.id == id }
    }

    /// Everything you finished today: to-dos, completed emails, ticked-off events.
    var doneToday: [DoneItem] { done(on: Date()) }

    /// Everything you finished on a given day.
    func done(on day: Date) -> [DoneItem] {
        let start = Calendar.current.startOfDay(for: day)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start)!
        var out: [DoneItem] = []
        for t in todos where t.done && t.deletedAt == nil {
            if let d = t.doneAt, d >= start, d < end { out.append(DoneItem(id: "t|\(t.id)", title: t.title, at: d, kind: .todo)) }
        }
        for m in metas.values where m.completed {
            if let d = m.completedAt, d >= start, d < end {
                out.append(DoneItem(id: "m|\(m.key)", title: m.cachedTitle.isEmpty ? "Email" : m.cachedTitle, at: d, kind: .email))
            }
        }
        for e in completedEvents.values where e.completedAt >= start && e.completedAt < end {
            out.append(DoneItem(id: e.key, title: e.title, at: e.completedAt, kind: .event))
        }
        return out.sorted { $0.at > $1.at }
    }
}

struct DoneItem: Identifiable, Hashable {
    enum Kind { case todo, email, event }
    let id: String
    let title: String
    let at: Date
    let kind: Kind
    var icon: String {
        switch kind { case .todo: "checkmark.circle.fill"; case .email: "envelope.badge.fill"; case .event: "calendar.badge.checkmark" }
    }
}

extension Int {
    func clamped(_ lo: Int, _ hi: Int) -> Int { Swift.min(hi, Swift.max(lo, self)) }
}

/// "25:00" or "1:05:00".
func clock(_ t: TimeInterval) -> String {
    let s = Int(t.rounded(.up))
    return s >= 3600 ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60) : String(format: "%d:%02d", s / 60, s % 60)
}

/// "1 h 15 min" / "40 min".
func duration(_ t: TimeInterval) -> String {
    let m = Int((t / 60).rounded())
    return m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(m) min"
}
