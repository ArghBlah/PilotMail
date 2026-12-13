import SwiftUI
import UserNotifications

// MARK: - Weekly review (8.1)
//
// A short walk through the week, one step at a time: empty your head, deal with overdue to-dos, look at
// to-dos with no date, nudge people you're waiting on, check what you set aside, and see the week ahead.
// Every step can be skipped. A weekly reminder (Settings → Your Day → Weekly Review) says when it's time.

@MainActor
@Observable
final class WeeklyReview {
    static let shared = WeeklyReview()
    static let onKey = "weeklyReviewOn"
    static let dayKey = "weeklyReviewDay"          // 1 = Sunday … 7 = Saturday
    static let minuteKey = "weeklyReviewMinute"    // minutes after midnight
    static let lastKey = "weeklyReviewLast"
    private static let notificationID = "weekly-review"

    var isOpen = false

    var reminderOn: Bool = UserDefaults.standard.object(forKey: WeeklyReview.onKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(reminderOn, forKey: WeeklyReview.onKey); scheduleReminder() }
    }
    var weekday: Int = UserDefaults.standard.object(forKey: WeeklyReview.dayKey) as? Int ?? 6 {          // Friday
        didSet { UserDefaults.standard.set(weekday, forKey: WeeklyReview.dayKey); scheduleReminder() }
    }
    var minute: Int = UserDefaults.standard.object(forKey: WeeklyReview.minuteKey) as? Int ?? 16 * 60 {     // 4 pm
        didSet { UserDefaults.standard.set(minute, forKey: WeeklyReview.minuteKey); scheduleReminder() }
    }
    private(set) var last: Date? = UserDefaults.standard.object(forKey: WeeklyReview.lastKey) as? Date

    func open() { isOpen = true }

    func finished() {
        last = Date()
        UserDefaults.standard.set(last, forKey: Self.lastKey)
    }

    /// A notification at the same time every week.
    func scheduleReminder() {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [Self.notificationID])
        guard reminderOn else { return }
        let content = UNMutableNotificationContent()
        content.title = "Time for your weekly review"
        content.body = "About 15 minutes to tidy up the week. In Pilot Mail: Day → Weekly Review, or ⌘K and type \"review\"."
        content.sound = .default
        content.threadIdentifier = "day"
        var when = DateComponents()
        when.weekday = weekday
        when.hour = minute / 60
        when.minute = minute % 60
        let trigger = UNCalendarNotificationTrigger(dateMatching: when, repeats: true)
        center.add(UNNotificationRequest(identifier: Self.notificationID, content: content, trigger: trigger))
    }

    /// "Friday at 4:00 PM"
    var whenText: String {
        let name = Calendar.current.weekdaySymbols[max(0, min(6, weekday - 1))]
        let time = Calendar.current.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date()) ?? Date()
        return "\(name) at \(time.formatted(date: .omitted, time: .shortened))"
    }
}

// MARK: - The review itself

struct WeeklyReviewView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openWindow) private var openWindow
    @State private var step = 0
    @State private var brainDump = ""
    @State private var added: [String] = []
    @State private var prepNote = ""

    private let steps: [(title: String, icon: String)] = [
        ("Empty your head", "brain.head.profile"),
        ("Overdue to-dos", "exclamationmark.circle"),
        ("To-dos with no date", "questionmark.circle"),
        ("Waiting on people", "hourglass"),
        ("Set aside", "rectangle.stack"),
        ("The week ahead", "calendar"),
        ("Done", "checkmark.seal")
    ]

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch step {
                    case 0: emptyYourHead
                    case 1: overdueStep
                    case 2: undatedStep
                    case 3: waitingStep
                    case 4: setAsideStep
                    case 5: weekAheadStep
                    default: doneStep
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(width: 620, height: 560)
    }

    // MARK: Frame

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(steps[step].title, systemImage: steps[step].icon).font(.title2.bold())
                Spacer()
                Text("Step \(min(step + 1, steps.count)) of \(steps.count)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .pilotRollingNumber(step)
            }
            HStack(spacing: 5) {
                ForEach(0..<steps.count, id: \.self) { i in
                    Capsule()
                        .fill(i <= step ? Color.accentColor : Color.secondary.opacity(0.22))
                        .frame(height: 4)
                }
            }
            .pilotAnimation(step)
        }
        .padding(20)
        .daySkyBackground(strength: 0.45)
    }

    private var footer: some View {
        HStack {
            Button("Stop for Now") { dismiss() }
                .pilotGlassButtons(classic: .bordered)
                .keyboardShortcut(.cancelAction)
            Spacer()
            if step > 0 && step < steps.count - 1 {
                Button("Back") { withPilotAnimation { step -= 1 } }
                    .pilotGlassButtons(classic: .bordered)
            }
            if step < steps.count - 1 {
                Button(step == steps.count - 2 ? "Finish" : "Next") {
                    withPilotAnimation { step += 1 }
                    if step == steps.count - 1 { WeeklyReview.shared.finished() }
                }
                .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                Button("Close") { dismiss() }
                    .pilotGlassButtons(prominent: true, classic: .borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
    }

    private func intro(_ text: String) -> some View {
        Text(text).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func allClear(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .foregroundStyle(.green)
            .padding(.vertical, 8)
    }

    // MARK: 1. Empty your head

    private var emptyYourHead: some View {
        VStack(alignment: .leading, spacing: 12) {
            intro("Anything on your mind: things to do, to buy, to reply to, to remember. Type each one and press Return. They become to-dos with no date, so you can sort them out in a minute. Don't organise them yet.")
            TextField("Something on your mind…", text: $brainDump)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    let t = brainDump.trimmingCharacters(in: .whitespaces)
                    guard !t.isEmpty else { return }
                    _ = model.addTodo(title: t)
                    added.append(t)
                    brainDump = ""
                }
            ForEach(Array(added.enumerated()), id: \.offset) { _, t in
                Label(t, systemImage: "checkmark").foregroundStyle(.secondary)
            }
            if added.isEmpty {
                Text("Nothing? That's fine. Press Next.").font(.callout).foregroundStyle(.tertiary)
            }
        }
    }

    // MARK: 2. Overdue

    private var overdue: [TodoItem] {
        model.liveTodos.filter(\.isOverdue).sorted { ($0.dueDate ?? .distantPast) < ($1.dueDate ?? .distantPast) }
    }

    private var overdueStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            intro("These were due before now. For each one: done, a new date, or no date. A to-do that keeps sliding might be too big. Break it down from its own page later, or let it go.")
            if overdue.isEmpty { allClear("Nothing overdue.") }
            ForEach(overdue) { t in
                todoRow(t, detail: t.dueDate.map { "Was due \($0.formatted(.relative(presentation: .named)))" } ?? "") {
                    Button("Today") { setDue(t, ReviewDates.laterToday) }
                    Button("Next Week") { setDue(t, ReviewDates.nextMonday) }
                    Button("No Date") { setDue(t, nil) }
                }
            }
        }
    }

    // MARK: 3. No date

    private var undated: [TodoItem] {
        Array(model.liveTodos.filter { !$0.done && $0.dueDate == nil }
            .sorted { $0.createdAt < $1.createdAt }
            .prefix(25))
    }

    private var undatedStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            intro("To-dos with no date, oldest first. Give the ones that matter a day. Delete the ones you're never going to do; that's allowed. The rest can stay as they are.")
            if undated.isEmpty { allClear("Every to-do has a date.") }
            ForEach(undated) { t in
                todoRow(t, detail: "Added \(t.createdAt.formatted(.relative(presentation: .named)))") {
                    Button("This Week") { setDue(t, ReviewDates.thisFriday) }
                    Button("Next Week") { setDue(t, ReviewDates.nextMonday) }
                    Button("Delete") { model.deleteTodo(t) }
                }
            }
        }
    }

    private func todoRow<B: View>(_ t: TodoItem, detail: String, @ViewBuilder buttons: () -> B) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Button { model.toggleDone(t) } label: { Image(systemName: t.done ? "checkmark.circle.fill" : "circle") }
                .buttonStyle(.plain)
                .help("Done")
            VStack(alignment: .leading, spacing: 2) {
                Text(t.title).strikethrough(t.done).lineLimit(2)
                if !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) { buttons() }
                .controlSize(.small)
                .disabled(t.done)
        }
        .padding(.vertical, 4)
    }

    private func setDue(_ t: TodoItem, _ date: Date?) {
        t.dueDate = date
        model.save()
        model.scheduleTodo(t)
    }

    // MARK: 4. Waiting on

    private var included: Set<String> { Set(model.includedAccounts.map(\.email)) }

    private var lateWaiting: [Conversation] {
        let calm = CalmMail.shared
        let now = Date()
        return model.conversations(from: (model.inboxThreads + model.reminderThreads + model.setAsideThreads + model.sentThreads)
            .filter { included.contains($0.account) })
            .filter { c in
                guard let w = calm.waiting[c.id] else { return false }
                return w.repliedAt == nil && w.due < now
            }
    }

    private var waitingStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            intro("You've been waiting on these longer than you planned. Send a quick nudge, give them a few more days, or stop waiting.")
            if lateWaiting.isEmpty { allClear("Nobody's late.") }
            ForEach(lateWaiting) { c in
                conversationRow(c) {
                    Button("Nudge…") { nudge(c) }
                    Button("3 More Days") { CalmMail.shared.waiting[c.id] = WaitInfo(since: Date(), days: 3, title: c.title) }
                    Button("Stop Waiting") { CalmMail.shared.stopWaiting(c.id) }
                }
            }
        }
    }

    private func nudge(_ c: Conversation) {
        let open = openWindow
        let m = model
        Task {
            guard let last = await m.loadMessages(c).last else { return }
            open(value: ComposeDraft.reply(to: last, all: false, me: last.account))
        }
    }

    // MARK: 5. Set aside

    private var setAside: [Conversation] {
        model.conversations(from: model.setAsideThreads.filter { included.contains($0.account) })
    }

    private var setAsideStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            intro("Mail you parked to deal with later. Is later now? Bring it back, archive it if it's done, or leave it parked.")
            if setAside.isEmpty { allClear("Nothing set aside.") }
            ForEach(setAside) { c in
                conversationRow(c) {
                    Button("Back to Inbox") { Task { await model.moveToInbox(c) } }
                    Button("Archive") { Task { await model.archive(c) } }
                }
            }
        }
    }

    private func conversationRow<B: View>(_ c: Conversation, @ViewBuilder buttons: () -> B) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "envelope").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(c.title).lineLimit(1)
                Text(c.participants.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            HStack(spacing: 4) { buttons() }.controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    // MARK: 6. The week ahead

    private var weekEnd: Date { Date().addingTimeInterval(7 * 86400) }

    private var upcomingEvents: [CalEvent] {
        model.events.filter { $0.start >= Calendar.current.startOfDay(for: Date()) && $0.start < weekEnd }
            .sorted { $0.start < $1.start }
    }

    private var upcomingTodos: [TodoItem] {
        model.liveTodos.filter { !$0.done && ($0.dueDate.map { $0 >= Date() && $0 < weekEnd } ?? false) }
            .sorted { ($0.dueDate ?? .distantFuture) < ($1.dueDate ?? .distantFuture) }
    }

    private var weekAheadStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            intro("The next 7 days. Anything to get ready, book, buy or send beforehand? Add it below.")
            HStack {
                TextField("Something to prepare…", text: $prepNote)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        let t = prepNote.trimmingCharacters(in: .whitespaces)
                        guard !t.isEmpty else { return }
                        _ = model.addTodo(title: t, due: ReviewDates.laterToday)
                        added.append(t)
                        prepNote = ""
                    }
            }
            Text("These are due today, so they're on your list straight away.").font(.caption).foregroundStyle(.secondary)

            Text("Events").font(.headline)
            if upcomingEvents.isEmpty { Text("Nothing on your calendars.").foregroundStyle(.secondary) }
            ForEach(upcomingEvents) { e in
                HStack(alignment: .firstTextBaseline) {
                    Circle().fill(Color(hex: e.calendarColor)).frame(width: 8, height: 8)
                    Text(e.title).lineLimit(1)
                    Spacer()
                    Text(e.allDay ? e.start.formatted(.dateTime.weekday(.wide)) : e.start.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
                        .foregroundStyle(.secondary)
                }
            }

            Text("To-dos due").font(.headline).padding(.top, 6)
            if upcomingTodos.isEmpty { Text("Nothing due this week.").foregroundStyle(.secondary) }
            ForEach(upcomingTodos) { t in
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "circle").foregroundStyle(.secondary)
                    Text(t.title).lineLimit(1)
                    Spacer()
                    Text(t.dueDate?.formatted(.dateTime.weekday(.abbreviated)) ?? "").foregroundStyle(.secondary)
                }
            }
        }
    }

    // MARK: 7. Done

    private var doneThisWeek: Int {
        let since = Date().addingTimeInterval(-7 * 86400)
        return model.todos.filter { $0.done && ($0.doneAt ?? .distantPast) > since && $0.deletedAt == nil }.count
    }

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Week reviewed. Nice work.", systemImage: "checkmark.seal.fill")
                .font(.title3.bold()).foregroundStyle(.green)
            Text("You finished \(doneThisWeek) to-do\(doneThisWeek == 1 ? "" : "s") in the last 7 days\(added.isEmpty ? "" : ", and got \(added.count) thing\(added.count == 1 ? "" : "s") out of your head").")
            Text(WeeklyReview.shared.reminderOn ? "Next reminder: \(WeeklyReview.shared.whenText). Change it in Settings → Your Day → Weekly Review."
                                                 : "The weekly reminder is off. Turn it on in Settings → Your Day → Weekly Review.")
                .foregroundStyle(.secondary)
        }
    }
}

/// The dates the review's buttons use.
enum ReviewDates {
    /// 5 pm today, or an hour from now if it's later than that.
    static var laterToday: Date {
        let five = Calendar.current.date(bySettingHour: 17, minute: 0, second: 0, of: Date()) ?? Date()
        return five > Date() ? five : Date().addingTimeInterval(3600)
    }
    /// This Friday at 5 pm (next Friday if it's already the weekend).
    static var thisFriday: Date { next(weekday: 6, hour: 17, allowToday: true) }
    /// Next Monday at 9 am.
    static var nextMonday: Date { next(weekday: 2, hour: 9, allowToday: false) }

    private static func next(weekday: Int, hour: Int, allowToday: Bool) -> Date {
        let cal = Calendar.current
        var comps = DateComponents()
        comps.weekday = weekday
        comps.hour = hour
        let start = allowToday ? cal.startOfDay(for: Date()) : Date()
        let found = cal.nextDate(after: start, matching: comps, matchingPolicy: .nextTime) ?? Date()
        return found > Date() ? found : laterToday
    }
}

// MARK: - Settings → Your Day → Weekly Review

struct WeeklyReviewSettings: View {
    @Bindable var review = WeeklyReview.shared

    var body: some View {
        Form {
            Section {
                Button("Start a Weekly Review Now") { review.open() }
                    .buttonStyle(.borderedProminent)
                if let last = review.last {
                    LabeledContent("Last review", value: last.formatted(date: .abbreviated, time: .shortened))
                }
                Text("Seven short steps: empty your head, overdue to-dos, to-dos with no date, people you're waiting on, mail you set aside, and the week ahead. Skip any step with Next. Also in the Day menu, and ⌘K → \"review\".")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("Reminder") {
                Toggle("Remind me every week", isOn: $review.reminderOn)
                Picker("Day", selection: $review.weekday) {
                    ForEach(1...7, id: \.self) { d in Text(Calendar.current.weekdaySymbols[d - 1]).tag(d) }
                }
                .disabled(!review.reminderOn)
                DatePicker("Time", selection: Binding(
                    get: { Calendar.current.date(bySettingHour: review.minute / 60, minute: review.minute % 60, second: 0, of: Date()) ?? Date() },
                    set: { d in
                        let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                        review.minute = (c.hour ?? 16) * 60 + (c.minute ?? 0)
                    }), displayedComponents: .hourAndMinute)
                    .datePickerStyle(.stepperField)
                    .disabled(!review.reminderOn)
            }
        }
        .formStyle(.grouped)
    }
}
