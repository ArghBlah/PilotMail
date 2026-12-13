import SwiftUI
import AppKit

/// "Just one thing": covers the window and shows only what to do now.
struct FocusView: View {
    @Environment(AppModel.self) private var model
    @State private var focus = PilotFocus.shared

    var body: some View {
        @Bindable var focus = focus
        VStack(spacing: 0) {
            HStack {
                PilotSegments(selection: $focus.mode, options: PilotFocus.FocusMode.allCases.map { ($0, $0.rawValue) })
                    .fixedSize()
                Spacer()
                TimeContext()
                Spacer()
                PilotQuietActionButton(title: "Leave focus", icon: "xmark.circle", tint: .secondary) {
                    focus.close()
                }
                .keyboardShortcut(.cancelAction)
                .help("Leave focus mode (Esc)")
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            if focus.mode == .todo {
                EnergyBar(compact: true).padding(.horizontal, 16).padding(.bottom, 10)
                    .help("Tell focus mode how you feel and where you are, and it suggests to-dos that fit")
            }
            Divider()

            HStack(alignment: .top, spacing: 0) {
                Group {
                    switch focus.mode {
                    case .todo: TodoFocusPane()
                    case .email: EmailFocusPane()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                VStack(alignment: .leading, spacing: 14) {
                    TimerPanel()
                        .padding(14)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06)))
                    DoneTodayList(compact: true)
                        .padding(14)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06)))
                    Spacer(minLength: 0)
                }
                .padding(14)
                .frame(width: 300)
            }
        }
        .themedBackground()
    }
}

/// "Standup in 47 min" — so time doesn't sneak up on you.
struct TimeContext: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            HStack(spacing: 6) {
                if let now = model.currentEvent {
                    Image(systemName: "calendar.badge.clock").foregroundStyle(.orange)
                    Text("Now: **\(now.title)** until \(now.end.formatted(date: .omitted, time: .shortened))")
                } else if let next = model.nextEvent {
                    let mins = Int(next.start.timeIntervalSince(ctx.date) / 60)
                    Image(systemName: "calendar").foregroundStyle(mins <= 15 ? .orange : .secondary)
                    if Calendar.current.isDateInToday(next.start) {
                        Text("**\(next.title)** in \(mins < 60 ? "\(mins) min" : duration(TimeInterval(mins * 60)))")
                    } else {
                        Text("Nothing else on your calendar today")
                    }
                } else {
                    if let block = RoutineStore.shared.currentBlock(model: model), let end = block.end {
                        Image(systemName: "rectangle.split.3x1").foregroundStyle(Color(hex: block.routine.colorHex))
                        Text("**\(block.routine.title)** until \(end.formatted(date: .omitted, time: .shortened)) · nothing else on your calendar today")
                    } else {
                        Text("Nothing else on your calendar today").foregroundStyle(.secondary)
                    }
                }
            }
            .font(.callout)
        }
    }
}

// MARK: - One to-do

struct TodoFocusPane: View {
    @Environment(AppModel.self) private var model
    @State private var focus = PilotFocus.shared
    @State private var editingNote = false

    private var queue: [TodoItem] { model.focusQueue(skipping: focus.skipped) }
    private var current: TodoItem? {
        if let t = model.todo(id: focus.currentTodoID), !t.done, t.isLive { return t }
        return queue.first
    }

    var body: some View {
        Group {
            if let t = current {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if !t.resumeNote.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Label("Where you left off", systemImage: "bookmark.fill").font(.caption.bold()).foregroundStyle(.orange)
                                Text(t.resumeNote).font(.title3)
                                if let d = t.resumeNoteAt {
                                    Text(d.formatted(.relative(presentation: .named))).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                        }

                        if DayRhythm.shared.isPicked(t.id) {
                            Label("One of today's picks", systemImage: "sun.max.fill").font(.caption.bold()).foregroundStyle(.orange)
                        }
                        Text(t.title).font(.largeTitle.bold()).textSelection(.enabled)

                        HStack(spacing: 6) {
                            PriorityBadge(priority: t.priority)
                            if let d = t.dueDate {
                                Chip(text: t.needsNewDate ? "Was planned for \(d.formatted(date: .abbreviated, time: .omitted))" : "Due \(d.formatted(date: .abbreviated, time: .shortened))", color: t.needsNewDate ? .brown : .orange, icon: "flag.fill")
                            }
                            if let p = model.plannedMinutes(t) {
                                let soFar = t.actualMinutes.map { " · \(estimateText(Int($0.rounded()))) so far" } ?? ""
                                Chip(text: "Plan ~\(estimateText(p))\(soFar)", color: .purple, icon: "hourglass")
                                    .help(EstimateHowItWorks.short)
                            }
                            if let p = model.project(t.projectID) {
                                Chip(text: p.name, color: Color(hex: p.colorHex), icon: "folder.fill")
                            }
                            if t.focusSeconds >= 60 {
                                Chip(text: "\(duration(t.focusSeconds)) so far", color: .purple, icon: "timer")
                            }
                        }
                        StepsEditor(todo: t, big: true)
                            .padding(14)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.primary.opacity(0.06)))
                        if !t.notes.isEmpty {
                            Text(t.notes).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        if !t.conversationTitle.isEmpty {
                            Button { focus.close(); model.open(t) } label: {
                                Label("Open the email: \(t.conversationTitle)", systemImage: "envelope")
                            }
                            .buttonStyle(.link)
                        }

                        HStack(spacing: 10) {
                            if focus.isActive && focus.timerTodoID == t.id && !focus.phase.isBreak {
                                Label("Timer running", systemImage: "timer").foregroundStyle(.purple)
                            } else {
                                Button { focus.startFocus(todo: t) } label: {
                                    Label("Start \(focus.focusMinutes) min", systemImage: "play.fill").frame(minWidth: 120)
                                }
                                .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                                .controlSize(.large)
                                .keyboardShortcut(.defaultAction)
                            }
                            Button {
                                if focus.timerTodoID == t.id && focus.isActive { focus.stop(record: true) }
                                model.toggleDone(t)
                                t.resumeNote = ""
                                model.save()
                                focus.currentTodoID = nil
                            } label: { Label("Done", systemImage: "checkmark").frame(minWidth: 80) }
                                .pilotGlassButtons(classic: .bordered)
                                .controlSize(.large)
                                .keyboardShortcut(.return, modifiers: .command)
                            Button {
                                focus.skipped.insert(t.id)
                                focus.currentTodoID = nil
                                focus.askResumeFor = t.focusSeconds > 0 || !t.resumeNote.isEmpty ? t.id : nil
                            } label: { Label("Not now", systemImage: "arrow.uturn.right").frame(minWidth: 80) }
                                .pilotGlassButtons(classic: .bordered)
                                .controlSize(.large)
                                .help("Skip it for now. It comes back next time you open focus mode.")
                            Button { focus.askResumeFor = t.id } label: { Label("Where was I…", systemImage: "bookmark") }
                                .pilotGlassButtons(classic: .bordered)
                                .controlSize(.large)
                                .help("Write down the next step, so it's easy to pick up again")
                        }
                        .padding(.top, 6)

                        let rest = queue.filter { $0.id != t.id }.count
                        Text(rest == 0 ? "This is the last one. 🎉" : "\(rest) more after this — hidden for now.")
                            .font(.callout).foregroundStyle(.secondary)
                        if !focus.skipped.isEmpty {
                            Button("Bring back the \(focus.skipped.count) I skipped") { focus.skipped = [] }.buttonStyle(.link)
                        }
                    }
                    .padding(32)
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity)
                }
                .onAppear { focus.currentTodoID = t.id }
                .onChange(of: t.id) { focus.currentTodoID = t.id }
            } else {
                PilotEmpty(title: "Nothing left to do", symbol: "sun.max",
                           message: focus.skipped.isEmpty ? "Every to-do is done. Enjoy it." : "You've skipped the rest for now.",
                           tint: .orange, accent: "sparkles",
                           actionTitle: focus.skipped.isEmpty ? "Reply to emails instead" : "Bring back the ones I skipped") {
                    if focus.skipped.isEmpty { focus.mode = .email } else { focus.skipped = [] }
                }
            }
        }
    }
}

// MARK: - Emails, one by one

struct EmailFocusPane: View {
    @Environment(AppModel.self) private var model
    @State private var focus = PilotFocus.shared
    @State private var sheet: ActionSheet?

    var body: some View {
        let queue = model.focusEmails(skipping: focus.skippedEmails)
        if let c = queue.first {
            VStack(spacing: 0) {
                HStack {
                    Text("Email 1 of \(queue.count)").font(.headline)
                    Text("Set Aside, then inbox emails with open to-dos, oldest first").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button { Task { await model.complete(c) } } label: { Label("Complete & next", systemImage: "checkmark") }
                        .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                    PilotQuietActionButton(title: "Not now", icon: "arrow.uturn.right", tint: .secondary) {
                        focus.skippedEmails.insert(c.id)
                    }
                }
                .padding(12)
                Divider()
                ThreadView(conversation: c, sheet: $sheet)
                    .id(c.id)
            }
            .sheet(item: $sheet) { kind in
                ActionPickerSheet(kind: kind, conversations: [c], onSnooze: { conv, date in
                    SnoozeManager.shared.snooze(conv, until: date)
                })
            }
        } else {
            PilotEmpty(title: "No emails waiting", symbol: "tray", message: "Nothing in Set Aside, and no inbox emails with open to-dos.",
                       tint: .blue, accent: "checkmark",
                       actionTitle: focus.skippedEmails.isEmpty ? "Work on a to-do instead" : "Bring back the ones I skipped") {
                if focus.skippedEmails.isEmpty { focus.mode = .todo } else { focus.skippedEmails = [] }
            }
        }
    }
}

// MARK: - Timer

struct TimerPanel: View {
    @State private var focus = PilotFocus.shared
    @AppStorage("pomodoroOn") private var pomodoro = true
    @AppStorage("focusMinutes") private var focusMinutes = 25

    var body: some View {
        VStack(spacing: 10) {
            HStack {
                Text(focus.phase.label).font(.headline)
                if pomodoro { Text("Round \(focus.round)").font(.caption).foregroundStyle(.secondary) }
                Spacer()
                Toggle("Pomodoro", isOn: $pomodoro).toggleStyle(.switch).controlSize(.mini)
                    .help("Pomodoro: \(focus.focusMinutes) min focus, \(focus.shortBreakMinutes) min break, a longer break every \(focus.roundsBeforeLong) rounds. Change the times in Settings → Focus.")
            }
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                let left = focus.remaining(at: ctx.date)
                ZStack {
                    Circle().stroke(.quaternary, lineWidth: 10)
                    Circle()
                        .trim(from: 0, to: focus.length > 0 ? left / focus.length : 0)
                        .stroke(focus.phase.isBreak ? Color.green : Color.purple, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.linear(duration: 1), value: left)
                    VStack(spacing: 2) {
                        Text(clock(left)).font(.system(size: 34, weight: .semibold, design: .rounded)).monospacedDigit()
                        if !focus.timerTitle.isEmpty && focus.isActive && !focus.phase.isBreak {
                            Text(focus.timerTitle).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
                        }
                    }
                    .padding(20)
                }
                .frame(width: 170, height: 170)
            }

            HStack {
                if focus.isRunning {
                    Button { focus.pause() } label: { Label("Pause", systemImage: "pause.fill") }
                } else if focus.pausedLeft != nil {
                    Button { focus.resume() } label: { Label("Resume", systemImage: "play.fill") }
                } else if focus.phase.isBreak {
                    Button { focus.startBreak(long: focus.phase == .longBreak) } label: { Label("Start break", systemImage: "cup.and.saucer") }
                } else {
                    Menu {
                        ForEach([5, 10, 15, 25, 45, 60, 90], id: \.self) { m in
                            Button("\(m) minutes") { focus.startFocus(minutes: m, todo: AppModel.shared.todo(id: focus.currentTodoID)) }
                        }
                    } label: { Label("Start \(focusMinutes) min", systemImage: "play.fill") } primaryAction: {
                        focus.startFocus(todo: AppModel.shared.todo(id: focus.currentTodoID))
                    }
                    .fixedSize()
                }
                if focus.isActive {
                    if focus.phase.isBreak {
                        Button("Skip break") { focus.skipBreak() }
                    } else {
                        Button { focus.stop(record: true) } label: { Label("Stop", systemImage: "stop.fill") }
                    }
                }
            }
            Text("Focused today: \(duration(focus.focusedToday))").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

/// Shows in the toolbar while a timer runs, so it's visible everywhere. Click it to return to focus mode.
struct TimerPill: View {
    @State private var focus = PilotFocus.shared
    var body: some View {
        if focus.isActive || focus.phase.isBreak {
            Button { focus.open(focus.mode) } label: {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    HStack(spacing: 4) {
                        Image(systemName: focus.phase.isBreak ? "cup.and.saucer.fill" : (focus.isRunning ? "timer" : "pause.circle"))
                        Text(clock(focus.remaining(at: ctx.date))).monospacedDigit()
                            .pilotRollingNumber(clock(focus.remaining(at: ctx.date)))
                    }
                    .foregroundStyle(focus.phase.isBreak ? .green : .purple)
                }
            }
            .help(focus.phase.isBreak ? "On a break. Click to open focus mode." : "Focusing on “\(focus.timerTitle)”. Click to open focus mode.")
        }
    }
}

// MARK: - Prompts

/// "Where was I?" — the very next step, written when you stop, shown first when you come back.
struct ResumeNoteSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Bindable var todo: TodoItem
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Where were you?", systemImage: "bookmark.fill").font(.title3.bold())
            Text(todo.title).foregroundStyle(.secondary)
            Text("Write the very next step, so it's easy to start again. For example: “Reply to Sam's question about page 3.”")
                .font(.callout)
            TextField("Next step…", text: $text, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)
                .onSubmit(save)
            HStack {
                if !todo.resumeNote.isEmpty {
                    Button("Clear note", role: .destructive) { todo.resumeNote = ""; todo.resumeNoteAt = nil; model.save(); dismiss() }
                }
                Spacer()
                Button("Skip") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save", action: save).keyboardShortcut(.defaultAction)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { text = todo.resumeNote }
    }

    private func save() {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        todo.resumeNote = t
        todo.resumeNoteAt = Date()
        model.save()
        dismiss()
    }
}

/// After a focus stretch ends: what you got done, and whether you finished.
struct StretchDoneSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let record: FocusRecord
    @State private var note = ""
    @State private var next = ""

    var body: some View {
        let todo = model.todo(id: record.todoID)
        VStack(alignment: .leading, spacing: 12) {
            Label("Nice — \(duration(record.end.timeIntervalSince(record.start))) of focus", systemImage: "sparkles").font(.title3.bold())
            if let todo { Text(todo.title).foregroundStyle(.secondary) }
            TextField("What did you get done? (optional)", text: $note, axis: .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(1...4)
            if let todo, !todo.done {
                TextField("Not finished? The next step (optional)", text: $next, axis: .vertical)
                    .textFieldStyle(.roundedBorder).lineLimit(1...4)
            }
            HStack {
                if let todo, !todo.done {
                    Button { save(); model.toggleDone(todo); todo.resumeNote = ""; model.save(); dismiss() } label: {
                        Label("I finished it", systemImage: "checkmark")
                    }
                }
                Spacer()
                Button("Save") { save(); dismiss() }.keyboardShortcut(.defaultAction)
            }
            Text(PilotFocus.shared.phase.isBreak ? "Your break has started." : "")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 440)
    }

    private func save() {
        let n = note.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { PilotFocus.shared.setNote(n, for: record.id) }
        let s = next.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty, let t = model.todo(id: record.todoID) {
            t.resumeNote = s
            t.resumeNoteAt = Date()
            model.save()
        }
    }
}

// MARK: - Done today

struct DoneTodayList: View {
    @Environment(AppModel.self) private var model
    var compact = false
    var day = Date()                 // which day to list (yesterday, for a missed evening check-in)
    @State private var focus = PilotFocus.shared

    var body: some View {
        let items = model.done(on: day)
        let sessions = focus.records.filter { Calendar.current.isDate($0.end, inSameDayAs: day) }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(Calendar.current.isDateInToday(day) ? "Done today" : Calendar.current.isDateInYesterday(day) ? "Done yesterday" : "Done \(day.formatted(.dateTime.weekday(.wide)))", systemImage: "checkmark.seal.fill").font(.headline).foregroundStyle(.green)
                Spacer()
                Text("\(items.count)").font(.headline.monospacedDigit())
            }
            if items.isEmpty && sessions.isEmpty {
                Text("Things you finish today show up here.").font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(items) { i in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: i.icon).foregroundStyle(.green)
                            Text(i.title).lineLimit(compact ? 2 : nil)
                            Spacer(minLength: 4)
                            Text(i.at.formatted(date: .omitted, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                        .font(.callout)
                    }
                    if !sessions.isEmpty {
                        Divider().padding(.vertical, 2)
                        Text("Focus: \(sessions.count) stretch\(sessions.count == 1 ? "" : "es"), \(duration(sessions.reduce(0) { $0 + $1.end.timeIntervalSince($1.start) }))")
                            .font(.caption.bold()).foregroundStyle(.purple)
                        ForEach(sessions.reversed()) { s in
                            VStack(alignment: .leading, spacing: 1) {
                                Text("\(s.title) · \(Int(s.minutes.rounded())) min").font(.caption)
                                if !s.note.isEmpty { Text(s.note).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: compact ? 360 : 220)
        }
    }
}

/// The strip at the top of To-dos: "✓ 5 done today · 1 h 15 min focused".
struct DoneTodayStrip: View {
    @Environment(AppModel.self) private var model
    @AppStorage("showDoneToday") private var show = false
    @State private var focus = PilotFocus.shared

    var body: some View {
        let n = model.doneToday.count
        VStack(alignment: .leading, spacing: 8) {
            Button { withAnimation(.easeOut(duration: 0.15)) { show.toggle() } } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption.bold()).rotationEffect(.degrees(show ? 90 : 0))
                    Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).pilotBounce(n)
                    Text(n == 0 ? "Nothing done yet today, and that's fine" : "\(n) done today").pilotRollingNumber(n)
                    if focus.focusedToday >= 60 { Text("· \(duration(focus.focusedToday)) focused").foregroundStyle(.purple) }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if show { DoneTodayList().padding(.leading, 18) }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(Color.green.opacity(0.06))
    }
}

// MARK: - Settings → Focus

struct FocusSettings: View {
    @AppStorage("pomodoroOn") private var pomodoro = true
    @AppStorage("focusMinutes") private var focusMinutes = 25
    @AppStorage("shortBreakMinutes") private var shortBreak = 5
    @AppStorage("longBreakMinutes") private var longBreak = 15
    @AppStorage("roundsBeforeLong") private var rounds = 4
    @AppStorage("autoStartBreaks") private var autoBreaks = true
    @AppStorage("timerSound") private var sound = "Glass"

    var body: some View {
        Form {
            Section("Focus timer") {
                Stepper("Focus length: \(focusMinutes) min", value: $focusMinutes, in: 5...120, step: 5)
                Toggle("Pomodoro (focus, break, repeat)", isOn: $pomodoro)
                if pomodoro {
                    Stepper("Short break: \(shortBreak) min", value: $shortBreak, in: 1...30)
                    Stepper("Long break: \(longBreak) min", value: $longBreak, in: 5...60, step: 5)
                    Stepper("Long break after every \(rounds) rounds", value: $rounds, in: 2...8)
                    Toggle("Start breaks automatically", isOn: $autoBreaks)
                }
                Picker("Sound when time's up", selection: $sound) {
                    ForEach(["Glass", "Hero", "Ping", "Purr", "Submarine", "Tink", "Blow", "Bottle"], id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: sound) { NSSound(named: NSSound.Name(sound))?.play() }
            }
            Section {
                Text("Open focus mode with the target button in the toolbar (⇧⌘F). It shows one to-do at a time, picked from what's overdue, due soon, high priority, or half-finished. Switch to “Emails to reply to” to work through Set Aside one email at a time. Time you spend with the timer is saved on each to-do, for learning time estimates in a later update.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }
}
