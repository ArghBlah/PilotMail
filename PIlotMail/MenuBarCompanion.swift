import SwiftUI
import AppKit

/// A clock for the menu bar label. It ticks every second only while a focus timer is showing;
/// otherwise every 15 seconds is plenty for "Meeting in 5 min", and the app stays asleep in between.
/// (8.5) It really sleeps for those 15 seconds now (before, it woke every second to check). Starting Focus wakes it.
@MainActor @Observable
final class MenuClock {
    static let shared = MenuClock()
    var now = Date()
    @ObservationIgnored private var nap: Task<Void, Never>?

    private init() {
        Task { [weak self] in
            while true {
                let ticking = PilotFocus.shared.isActive
                let sleep = Task {
                    _ = try? await Task.sleep(for: .seconds(ticking ? 1 : 15), tolerance: .seconds(ticking ? 0.1 : 3))
                }
                self?.nap = sleep
                await sleep.value
                guard let self else { return }
                self.now = Date()
            }
        }
    }

    /// Wakes the clock now (Focus started, paused or resumed), so the menu bar doesn't wait up to 15 seconds.
    func wake() { nap?.cancel() }
}

/// What shows in the menu bar: the timer while it runs, a countdown when an event is close, otherwise the icon.
struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model
    @State private var focus = PilotFocus.shared
    @State private var clockSource = MenuClock.shared

    // One Text with the icon inside it: the menu bar shows that reliably.
    var body: some View {
        let _ = clockSource.now      // redraws when the clock ticks
        let now = Date()             // (always the real time, even between ticks)
        if focus.isActive {
            let icon = Image(systemName: focus.phase.isBreak ? "cup.and.saucer.fill" : (focus.isRunning ? "timer" : "pause.circle"))
            Text("\(icon) \(clock(focus.remaining(at: now)))").monospacedDigit()
        } else if let trip = TravelPlanner.shared.nextLeave(within: 30) {
            // (6.2) Time to leave soon (or now) for something with a place.
            let mins = Int(trip.leaveAt.timeIntervalSince(now) / 60)
            Text("\(Image(systemName: trip.mode.icon)) \(mins <= 0 ? "Leave now" : "Leave in \(mins) min")").monospacedDigit()
        } else if let next = model.nextEvent, next.start.timeIntervalSince(now) <= 15 * 60 {
            Text("\(Image(systemName: "calendar.badge.clock")) \(short(next.title)) \(max(1, Int(next.start.timeIntervalSince(now) / 60))) min")
        } else if showUnread, unread > 0 {
            // (5.5) New mail, even while Pilot Mail is tucked away in the menu bar.
            Text("\(Image(systemName: "envelope.badge")) \(unread)").monospacedDigit()
        } else {
            Image(systemName: "scope")
        }
    }

    @AppStorage("menuBarUnread") private var showUnread = true

    /// Unread conversations in the unified inbox (what the Inbox badge shows).
    private var unread: Int {
        let included = Set(model.includedAccounts.map(\.email))
        let held = CalmMail.shared.held          // waiting for your next mail delivery: not counted yet
        return model.inboxThreads.filter { $0.unread && included.contains($0.account) && !held.contains($0.id) }.count
    }

    private func short(_ s: String) -> String { s.count > 18 ? String(s.prefix(17)) + "…" : s }
}

/// The little window that opens from the menu bar.
struct CompanionView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var focus = PilotFocus.shared
    @State private var rhythm = DayRhythm.shared
    @State private var quick = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack {
                Text(Date().formatted(.dateTime.weekday(.wide).month().day())).font(.headline)
                Spacer()
                Text("✓ \(model.doneToday.count) · \(duration(focus.focusedToday)) focused")
                    .font(.caption).foregroundStyle(.secondary)
            }

            EnergyBar(compact: true)

            // (6.2) When to leave, for the next trip in the coming two hours.
            if let trip = TravelPlanner.shared.nextLeave(within: 120) {
                row(trip.mode.icon, .orange, "Leave at \(trip.leaveText) for \(trip.title)", "\(trip.minutes) min")
                if let tip = trip.weatherTip {
                    Label(tip, systemImage: "cloud.sun").font(.caption).foregroundStyle(.secondary)
                }
            }

            // Now / next
            TimelineView(.periodic(from: .now, by: 30)) { ctx in
                if let cur = model.currentEvent {
                    eventRow(cur, color: .orange, title: "Now: \(cur.title)", detail: "until \(cur.end.formatted(date: .omitted, time: .shortened))", prominentJoin: true)
                } else if let next = model.nextEvent, Calendar.current.isDateInToday(next.start) {
                    let mins = Int(next.start.timeIntervalSince(ctx.date) / 60)
                    eventRow(next, color: mins <= 15 ? .orange : .secondary, title: next.title,
                             detail: mins < 60 ? "in \(mins) min" : "at \(next.start.formatted(date: .omitted, time: .shortened))",
                             prominentJoin: mins <= 15)
                } else {
                    row("calendar", .secondary, "Nothing else on your calendar today", "")
                }
            }

            Divider()

            // The one thing + timer
            if focus.isActive {
                VStack(alignment: .leading, spacing: 6) {
                    Text(focus.phase.isBreak ? focus.phase.label : focus.timerTitle).font(.title3.bold()).lineLimit(2)
                    if let t = model.todo(id: focus.timerTodoID), let s = t.nextStep {
                        Label("Next step: \(s.text)", systemImage: "arrow.turn.down.right").font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            Text(clock(focus.remaining(at: ctx.date)))
                                .font(.system(size: 28, weight: .semibold, design: .rounded)).monospacedDigit()
                                .foregroundStyle(focus.phase.isBreak ? .green : .purple)
                        }
                        Spacer()
                        if focus.isRunning { Button { focus.pause() } label: { Image(systemName: "pause.fill") } }
                        else if focus.pausedLeft != nil { Button { focus.resume() } label: { Image(systemName: "play.fill") } }
                        if focus.phase.isBreak { Button("Skip break") { focus.skipBreak() } }
                        else { Button { focus.stop(record: true); bringUpMain() } label: { Image(systemName: "stop.fill") } }
                    }
                }
            } else if let t = (rhythm.picks.first { !$0.done }) ?? model.focusQueue().first {
                VStack(alignment: .leading, spacing: 6) {
                    Text(rhythm.isPicked(t.id) ? "TODAY'S PICK" : "YOUR ONE THING").font(.caption2.bold()).foregroundStyle(.secondary)
                    Text(t.title).font(.title3.bold()).lineLimit(3)
                    if !t.resumeNote.isEmpty {
                        Label(t.resumeNote, systemImage: "bookmark.fill").font(.callout).foregroundStyle(.orange).lineLimit(2)
                    } else if let s = t.nextStep {
                        Label("Next step: \(s.text)", systemImage: "arrow.turn.down.right").font(.callout).foregroundStyle(.secondary)
                    }
                    HStack {
                        Button { focus.startFocus(todo: t) } label: { Label("Start \(focus.focusMinutes) min", systemImage: "play.fill") }
                            .buttonStyle(.borderedProminent)
                        Button { model.toggleDone(t) } label: { Label("Done", systemImage: "checkmark") }
                        Spacer()
                        Button("Focus mode") { focus.open(.todo, todo: t); bringUpMain() }
                    }
                    .controlSize(.small)
                }
            } else {
                Text("Nothing to do. Enjoy it. ☀️").foregroundStyle(.secondary)
            }

            // Routines today: habits to tick, and the time block you're in
            let routinesToday = RoutineStore.shared.occurrences(on: Date(), model: model)
            if !routinesToday.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Routines today").font(.caption.bold()).foregroundStyle(.purple)
                    WrapLayout(spacing: 4) { ForEach(routinesToday) { RoutineChip(occurrence: $0) } }
                }
            }


            // Today's picks
            if !rhythm.picks.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Today's picks").font(.caption.bold()).foregroundStyle(.orange)
                    ForEach(rhythm.picks) { t in
                        Button { model.toggleDone(t) } label: {
                            HStack {
                                Image(systemName: t.done ? "checkmark.circle.fill" : "circle").foregroundStyle(t.done ? .green : .secondary)
                                Text(t.title).strikethrough(t.done).foregroundStyle(t.done ? .secondary : .primary).lineLimit(1)
                                Spacer()
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if !model.needsNewDate.isEmpty {
                Button { bringUpMain() } label: {
                    Label("\(model.needsNewDate.count) to-do\(model.needsNewDate.count == 1 ? "" : "s") need a new date", systemImage: "calendar.badge.clock")
                        .font(.callout).foregroundStyle(.brown)
                }
                .buttonStyle(.plain)
            }

            Divider()

            HStack {
                Image(systemName: "plus.circle.fill").foregroundStyle(.secondary)
                TextField("Quick add a to-do…", text: $quick)
                    .textFieldStyle(.plain)
                    .onSubmit {
                        let s = quick.trimmingCharacters(in: .whitespaces)
                        guard !s.isEmpty else { return }
                        _ = model.addTodo(title: s)
                        quick = ""
                    }
            }

            HStack {
                Button("Plan my day") { rhythm.show(.morning); bringUpMain() }
                Button("Wrap up") { rhythm.show(.evening); bringUpMain() }
                Spacer()
                Button { bringUpMain() } label: { Image(systemName: "macwindow") }.help("Open Pilot Mail")
                Button { NSApp.activate(ignoringOtherApps: true); openSettings() } label: { Image(systemName: "gearshape") }.help("Settings")
                if BackgroundMode.shared.enabled {
                    Button { BackgroundMode.shared.quitCompletely() } label: { Image(systemName: "power") }
                        .help("Quit Pilot Mail Completely (it stops checking mail)")
                }
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 340)
    }

    private func row(_ icon: String, _ color: Color, _ title: String, _ detail: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(color)
            Text(title).lineLimit(1)
            Spacer()
            Text(detail).foregroundStyle(color == .secondary ? .secondary : color)
        }
        .font(.callout)
    }

    private func eventRow(_ event: CalEvent, color: Color, title: String, detail: String, prominentJoin: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "calendar").foregroundStyle(color)
            Text(title).lineLimit(1)
            Spacer()
            if let conf = ConferenceDetector.detect(event: event).first {
                Button {
                    NSWorkspace.shared.open(conf.joinURL)
                } label: {
                    Label("Join", systemImage: "video.fill")
                        .font(.caption.weight(.semibold))
                }
                .pilotGlassButtons(prominent: prominentJoin, classic: prominentJoin ? .borderedProminent : .bordered)
                .controlSize(.mini)
                .help("Join \(conf.platform.rawValue)")
            }
            Text(detail).foregroundStyle(color == .secondary ? .secondary : color)
        }
        .font(.callout)
    }

    /// Brings the main window to the front, opening it if you closed it.
    private func bringUpMain() {
        BackgroundMode.shared.cameBack()          // (5.5) back in the Dock if it was tucked away
        NSApp.activate(ignoringOtherApps: true)
        if let w = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true && $0.canBecomeMain }) {
            w.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: "main")
        }
    }
}
