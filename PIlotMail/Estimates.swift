import SwiftUI

// MARK: - Time estimates that learn
//
// You guess how long a to-do takes. The focus timer records how long it really took (TodoItem.focusSeconds).
// Once a few to-dos have both, Pilot Mail knows your usual "multiplier" (overall, or per project / tag)
// and shows a realistic plan next to your guess, e.g. "you guessed 30 min · plan ~55 min".

extension TodoItem {
    /// Minutes the focus timer spent on it (nil if under a minute).
    var actualMinutes: Double? { focusSeconds >= 60 ? focusSeconds / 60 : nil }
}

struct EstimateLearning {
    let ratio: Double        // actual ÷ estimate (1.0 = spot on, 1.8 = takes 80% longer)
    let samples: Int
    let scope: String        // "overall", or the project / tag it's based on
}

extension AppModel {
    /// Finished to-dos with both a guess and real timer time: what the learning is based on.
    var estimateHistory: [TodoItem] {
        todos.filter { $0.done && $0.deletedAt == nil && ($0.estimateMinutes ?? 0) > 0 && $0.actualMinutes != nil }
            .sorted { ($0.doneAt ?? .distantPast) > ($1.doneAt ?? .distantPast) }
    }

    /// Your usual multiplier, as specific as the history allows: same project, then same tag, then overall.
    /// Needs at least 3 finished examples.
    func learning(for t: TodoItem? = nil) -> EstimateLearning? {
        let history = Array(estimateHistory.prefix(200))
        func median(_ items: [TodoItem]) -> Double? {
            let r = items.compactMap { i -> Double? in
                guard let e = i.estimateMinutes, e > 0, let a = i.actualMinutes else { return nil }
                return min(4, max(0.25, a / Double(e)))
            }.sorted()
            guard r.count >= 3 else { return nil }
            return r.count % 2 == 1 ? r[r.count / 2] : (r[r.count / 2 - 1] + r[r.count / 2]) / 2
        }
        if let t {
            if let pid = t.projectID {
                let same = history.filter { $0.projectID == pid }
                if let m = median(same) { return EstimateLearning(ratio: m, samples: same.count, scope: project(pid)?.name ?? "this project") }
            }
            for tagID in t.tagIDs {
                let same = history.filter { $0.tagIDs.contains(tagID) }
                if let m = median(same) { return EstimateLearning(ratio: m, samples: same.count, scope: "#\(tag(tagID)?.name ?? "tag")") }
            }
        }
        guard let m = median(history) else { return nil }
        return EstimateLearning(ratio: m, samples: history.count, scope: "overall")
    }

    /// Your guess, adjusted by what you usually take (rounded to 5 minutes).
    func plannedMinutes(_ t: TodoItem) -> Int? {
        guard let e = t.estimateMinutes, e > 0 else { return nil }
        guard let l = learning(for: t), abs(l.ratio - 1) >= 0.1 else { return e }
        return max(5, Int((Double(e) * l.ratio / 5).rounded()) * 5)
    }

    // MARK: Does the plan fit the day?

    struct DayFit {
        let planned: Int         // minutes of to-dos with estimates
        let free: Int            // minutes left today without meetings
        let unestimated: Int     // to-dos for today without a guess
        let count: Int
        var over: Int { planned - free }
    }

    /// The to-dos meant for a day: today's picks and anything due that day.
    func todos(for day: Date) -> [TodoItem] {
        let cal = Calendar.current
        var out = liveTodos.filter { !$0.done && $0.dueDate.map { cal.isDate($0, inSameDayAs: day) } == true && !$0.needsNewDate }
        if cal.isDateInToday(day) {
            for p in DayRhythm.shared.picks where !p.done && !out.contains(where: { $0.id == p.id }) { out.append(p) }
        }
        return out
    }

    func dayFit(_ day: Date = Date()) -> DayFit? {
        let list = todos(for: day)
        guard !list.isEmpty else { return nil }
        let planned = list.compactMap(plannedMinutes).reduce(0, +)
        return DayFit(planned: planned, free: freeMinutes(on: day), unestimated: list.filter { $0.estimateMinutes == nil }.count,
                      count: list.count)
    }

    /// Free minutes left in a day: from now (or 9:00) until your evening check-in time, minus meetings.
    func freeMinutes(on day: Date) -> Int {
        let (start, end) = workingWindow(day)
        guard end > start else { return 0 }
        var busy = busyIntervals(on: day)
        busy = busy.compactMap { iv in
            let s = max(iv.start, start), e = min(iv.end, end)
            return e > s ? DateInterval(start: s, end: e) : nil
        }
        // Merge overlaps, then subtract.
        busy.sort { $0.start < $1.start }
        var merged: [DateInterval] = []
        for iv in busy {
            if let last = merged.last, iv.start <= last.end {
                merged[merged.count - 1] = DateInterval(start: last.start, end: max(last.end, iv.end))
            } else { merged.append(iv) }
        }
        let busyMinutes = merged.reduce(0.0) { $0 + $1.duration } / 60
        return max(0, Int(end.timeIntervalSince(start) / 60 - busyMinutes))
    }

    /// The part of the day you can plan: 9:00 (or now) until your evening check-in time (5:30 by default).
    func workingWindow(_ day: Date) -> (Date, Date) {
        let cal = Calendar.current
        let dayStart = cal.date(bySettingHour: 9, minute: 0, second: 0, of: day)!
        let eveningMin = DayRhythm.shared.eveningMinutes
        var end = cal.date(bySettingHour: eveningMin / 60, minute: eveningMin % 60, second: 0, of: day)!
        if end <= dayStart { end = cal.date(bySettingHour: 18, minute: 0, second: 0, of: day)! }
        let start = cal.isDateInToday(day) ? max(dayStart, Date()) : dayStart
        return (start, end)
    }

    /// Meetings that day. Routines don't count: a "Work" block is when you do to-dos.
    /// Time you blocked for a to-do doesn't count either, since that to-do is already in the plan.
    func busyIntervals(on day: Date) -> [DateInterval] {
        let cal = Calendar.current
        let blocks = Set(liveTodos.compactMap { t in t.blockStart.map { "\(t.title)|\($0.timeIntervalSince1970)" } })
        return events.filter { !$0.allDay && cal.isDate($0.start, inSameDayAs: day) && !RoutineStore.shared.isRoutine($0)
            && !isCompleted($0) && $0.end > $0.start && !blocks.contains("\($0.title)|\($0.start.timeIntervalSince1970)") }
            .map { DateInterval(start: $0.start, end: $0.end) }
    }
}

// MARK: - Views

/// "~30 min" in lists.
func estimateText(_ minutes: Int) -> String { minutes >= 60 ? duration(Double(minutes * 60)) : "\(minutes) min" }

/// "Custom…": type any number of hours (and minutes), for things longer than the menu goes.
struct CustomDuration: View {
    @Environment(\.dismiss) private var dismiss
    let set: (Int) -> Void
    @State private var hours: Int
    @State private var mins: Int

    init(minutes: Int, set: @escaping (Int) -> Void) {
        self.set = set
        _hours = State(initialValue: minutes / 60)
        _mins = State(initialValue: (minutes % 60 / 5) * 5)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How long will it take?").font(.headline)
            HStack(spacing: 6) {
                TextField("", value: $hours, format: .number)
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 56)
                    .multilineTextAlignment(.trailing)
                    .onSubmit(done)
                Stepper("", value: $hours, in: 0...200).labelsHidden()
                Text("hours")
                Picker("", selection: $mins) {
                    ForEach(Array(stride(from: 0, to: 60, by: 5)), id: \.self) { Text("\($0) min").tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            HStack(spacing: 6) {
                ForEach([5, 6, 8, 10, 12], id: \.self) { h in
                    Button("\(h) h") { hours = h; mins = 0 }.controlSize(.small)
                }
            }
            HStack {
                if hours >= 8 {
                    Text("Tip: big ones are easier to start once they're broken into steps.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel") { dismiss() }
                Button("Set", action: done).keyboardShortcut(.defaultAction).disabled(hours * 60 + mins < 5)
            }
        }
        .padding(16)
        .frame(width: 330)
    }

    private func done() {
        let total = max(0, hours) * 60 + mins
        guard total >= 5 else { return }
        set(total)
        dismiss()
    }
}

/// The ⓘ next to estimates: hover for the short version, click for how it works and how far along it is.
struct EstimateHowItWorks: View {
    @Environment(AppModel.self) private var model
    @State private var showing = false

    static let short = "Estimates learn from the focus timer. Finish 3 to-dos that have an estimate and timer time, and Pilot Mail shows a realistic “plan” beside your guess."

    var body: some View {
        Button { showing.toggle() } label: { Image(systemName: "info.circle") }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
            .help(Self.short)
            .popover(isPresented: $showing, arrowEdge: .bottom) {
                let done = model.estimateHistory.count
                VStack(alignment: .leading, spacing: 10) {
                    Text("How estimates learn").font(.headline)
                    point("1", "Give the to-do an estimate: your honest guess.")
                    point("2", "Work on it with the focus timer running (Start Focus Timer, or ⇧⌘F). Only timer time counts.")
                    point("3", "Mark it done. Once 3 to-dos have both, a purple “plan ~…” appears beside new guesses.")
                    Divider()
                    if let l = model.learning() {
                        Text("Learned from \(l.samples) to-dos: things take about \(String(format: "%.1f", l.ratio))× your guess.")
                            .font(.callout.bold()).foregroundStyle(.purple)
                    } else {
                        Text("\(min(done, 3)) of 3 examples so far.").font(.callout.bold())
                    }
                    Text("It uses the same project or tag when there are 3 examples there, otherwise all your to-dos. Each result is kept between ¼× and 4×, so one wild day can't throw it off.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(16)
                .frame(width: 320)
            }
    }

    private func point(_ n: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(n).font(.caption.bold()).frame(width: 18, height: 18).background(Circle().fill(.purple.opacity(0.15)))
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// The Estimate row in a to-do.
struct EstimateRow: View {
    @Environment(AppModel.self) private var model
    @Bindable var todo: TodoItem
    @State private var custom = false
    private let choices = [5, 10, 15, 20, 30, 45, 60, 90, 120, 180, 240]

    var body: some View {
        TodoFieldRow {
            Label("Estimate", systemImage: "hourglass")
        } controls: {
            Menu(todo.estimateMinutes.map(estimateText) ?? "None") {
                Button("None") { todo.estimateMinutes = nil; model.save() }
                Divider()
                ForEach(choices, id: \.self) { m in Button(estimateText(m)) { todo.estimateMinutes = m; model.save() } }
                Divider()
                Button("Custom…") { custom = true }
            }
            .fixedSize()
            .popover(isPresented: $custom, arrowEdge: .bottom) {
                CustomDuration(minutes: todo.estimateMinutes ?? 300) { m in todo.estimateMinutes = m; model.save() }
            }
            if let e = todo.estimateMinutes, let plan = model.plannedMinutes(todo), plan != e, let l = model.learning(for: todo) {
                Text("plan ~\(estimateText(plan))").fontWeight(.semibold).foregroundStyle(.purple)
                    .help("Your to-dos \(l.scope == "overall" ? "" : "in \(l.scope) ")usually take \(String(format: "%.1f", l.ratio))× your guess (from \(l.samples) finished with the focus timer).")
            }
            if let a = todo.actualMinutes {
                Text("\(estimateText(Int(a.rounded()))) so far").font(.caption).foregroundStyle(.secondary)
            }
            EstimateHowItWorks()
        }
    }
}

/// "Today: ~4 h of to-dos, ~2 h 30 min free". Calm, and only a nudge.
struct DayFitBanner: View {
    @Environment(AppModel.self) private var model
    var day = Date()

    var body: some View {
        if let fit = model.dayFit(day), fit.planned > 0 || fit.unestimated > 0 {
            let fits = fit.over <= 0
            HStack(spacing: 8) {
                Image(systemName: fits ? "checkmark.circle" : "scalemass").foregroundStyle(fits ? .green : .orange)
                Group {
                    if fit.planned > 0 {
                        Text("\(Calendar.current.isDateInToday(day) ? "Today" : "That day"): ~\(estimateText(fit.planned)) of to-dos, ~\(estimateText(fit.free)) free")
                        if !fits { Text("· about \(estimateText(fit.over)) more than fits. Worth moving one?").foregroundStyle(.orange) }
                        else { Text("· it fits").foregroundStyle(.green) }
                    }
                    if fit.unestimated > 0 {
                        Text("\(fit.planned > 0 ? "·" : "") \(fit.unestimated) without an estimate").foregroundStyle(.secondary)
                    }
                }
                .font(.callout)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16).padding(.vertical, 6)
            .background((fits ? Color.green : Color.orange).opacity(0.06))
        }
    }
}

/// Settings → Insights: how good your guesses are.
struct EstimateInsights: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let history = model.estimateHistory
        VStack(alignment: .leading, spacing: 8) {
            HStack { Spacer(); EstimateHowItWorks() }.padding(.bottom, -8)
            if let l = model.learning() {
                let pct = Int(((l.ratio - 1) * 100).rounded())
                Text(abs(pct) < 10 ? "Your guesses are about right." :
                     pct > 0 ? "Things usually take \(String(format: "%.1f", l.ratio))× your guess (\(pct)% longer)." :
                               "Things usually take less time than you guess (\(-pct)% quicker).")
                    .font(.title3.bold())
                Text("Based on \(l.samples) finished to-dos that had an estimate and focus-timer time. New to-dos show a “plan ~…” next to your guess.")
                    .font(.caption).foregroundStyle(.secondary)
                let perProject = Dictionary(grouping: history.filter { $0.projectID != nil }, by: { $0.projectID! })
                    .compactMap { pid, items -> (String, Double)? in
                        guard items.count >= 3, let first = items.first, let l = model.learning(for: first), l.scope != "overall" else { return nil }
                        return (model.project(pid)?.name ?? "Project", l.ratio)
                    }
                if !perProject.isEmpty {
                    ForEach(perProject, id: \.0) { p in
                        HStack { Text(p.0); Spacer(); Text("\(String(format: "%.1f", p.1))×").monospacedDigit() }.font(.callout)
                    }
                }
            } else {
                Text("Not enough to learn from yet").font(.headline)
                Text("Give to-dos an estimate, then use the focus timer while you work on them. After 3 are finished, Pilot Mail shows how your guesses compare and adjusts new ones. (\(history.count) of 3 so far.)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !history.isEmpty {
                Divider()
                ForEach(history.prefix(6)) { t in
                    HStack {
                        Text(t.title).lineLimit(1)
                        Spacer()
                        Text("guessed \(estimateText(t.estimateMinutes ?? 0)) · took \(estimateText(Int((t.actualMinutes ?? 0).rounded())))")
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .font(.callout)
                }
            }
        }
    }
}
