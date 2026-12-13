import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - AI briefings in the check-ins
//
// Morning: "Your day at a glance": a few warm sentences about what's coming (meetings, routines, picks,
// what's due, replies that came in), and one suggestion for where to start.
// Evening: "Your day in a nutshell": what you got done, what's still open, and a heads-up about tomorrow.
// Written by Apple Intelligence on your Mac from facts Pilot Mail already has; nothing is sent anywhere.
// Without it, a plain summary is put together from the same facts.

enum BriefKind: String { case morning, evening }

extension TaskWriter {
    static func dayBrief(kind: BriefKind, facts: String) async -> String? {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *), isAvailable {
            do {
                let instructions = kind == .morning ? """
                    You write a short morning briefing for a person with ADHD. Warm, calm, encouraging, never pushy.
                    Use only the facts given. Never invent events, people or numbers.
                    3 or 4 short sentences of plain text, no lists, no markdown, no greeting line.
                    Mention the shape of the day (busy or open, when the free stretches are), anything time-sensitive,
                    and end with one concrete suggestion for where to start.
                    """ : """
                    You write a short end-of-day recap for a person with ADHD. Warm, kind, specific, never guilt-inducing.
                    Use only the facts given. Never invent anything.
                    3 or 4 short sentences of plain text, no lists, no markdown.
                    Celebrate what got done (name one or two real things), treat anything unfinished as normal,
                    and give a gentle heads-up about tomorrow if there is something early or important.
                    """
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: facts)
                let text = response.content.replacingOccurrences(of: "**", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if text.filter(\.isLetter).count > 20 { return text }
            } catch {
                // The model declined or failed; the plain version is shown instead.
            }
        }
        #endif
        return nil
    }
}

extension AppModel {
    /// Plain facts about a day, for the briefing (and the fallback when Apple Intelligence is off).
    func briefFacts(kind: BriefKind, day: Date) -> (facts: String, plain: String) {
        let cal = Calendar.current
        let time = { (d: Date) in d.formatted(date: .omitted, time: .shortened) }
        var facts: [String] = []
        var plain: [String] = []
        facts.append("Date: \(day.formatted(.dateTime.weekday(.wide).month(.wide).day()))")

        let meetings = events.filter { cal.isDate($0.start, inSameDayAs: day) && !$0.allDay && !RoutineStore.shared.isRoutine($0) }
            .sorted { $0.start < $1.start }
        let allDay = events.filter { cal.isDate($0.start, inSameDayAs: day) && $0.allDay && !RoutineStore.shared.isRoutine($0) }
        let routines = RoutineStore.shared.occurrences(on: day, model: self)

        if kind == .morning {
            if meetings.isEmpty { facts.append("Calendar: nothing scheduled") }
            else {
                facts.append("Calendar: " + meetings.prefix(8).map { "\(time($0.start))–\(time($0.end)) \($0.title)\($0.attendeeCount > 0 ? " (with \($0.attendeeCount) others)" : "")" }.joined(separator: "; "))
            }
            if !allDay.isEmpty { facts.append("All-day: " + allDay.map(\.title).joined(separator: ", ")) }
            if !routines.isEmpty {
                facts.append("Routines: " + routines.map { o in o.start.map { "\(o.routine.title) at \(time($0))" } ?? o.routine.title }.joined(separator: ", "))
            }
            let picks = DayRhythm.shared.picks(on: day).filter { !$0.done }
            if !picks.isEmpty { facts.append("Picked for today: " + picks.map(\.title).joined(separator: "; ")) }
            let due = todos(for: day).filter { !$0.done && !DayRhythm.shared.isPicked($0.id) }
            if !due.isEmpty { facts.append("Also due today: " + due.prefix(6).map(\.title).joined(separator: "; ")) }
            let late = needsNewDate.count
            if late > 0 { facts.append("Overdue to-dos needing a new date: \(late)") }
            if let fit = dayFit(day), fit.planned > 0 {
                facts.append("Planned to-do time about \(estimateText(fit.planned)), free time about \(estimateText(fit.free))")
            }
            let replied = CalmMail.shared.waiting.values.filter { $0.repliedAt != nil }
            if !replied.isEmpty { facts.append("Replies came in from: " + replied.compactMap(\.repliedBy).joined(separator: ", ")) }
            let vipUnread = inboxThreads.filter { $0.unread && CalmMail.shared.isVIP($0, self) }
            if !vipUnread.isEmpty { facts.append("Unread from VIPs: " + vipUnread.prefix(4).map { "\($0.from) (\($0.subject))" }.joined(separator: "; ")) }
            if let e = EnergyNow.shared.level { facts.append("Energy this morning: \(e.label.lowercased())") }
            let stalled = stalledProjects
            if !stalled.isEmpty { facts.append("Quiet projects: " + stalled.prefix(2).map { "\($0.project.name) (\($0.days) days)" }.joined(separator: ", ")) }

            plain.append(meetings.isEmpty ? "Your calendar is clear today."
                         : "\(meetings.count) thing\(meetings.count == 1 ? "" : "s") on your calendar, starting with \(meetings[0].title) at \(time(meetings[0].start)).")
            if !picks.isEmpty { plain.append("Your picks: \(picks.map(\.title).joined(separator: ", ")).") }
            else if !due.isEmpty { plain.append("\(due.count) to-do\(due.count == 1 ? " is" : "s are") due today.") }
            if !replied.isEmpty { plain.append("\(replied.count) repl\(replied.count == 1 ? "y" : "ies") you were waiting on came in.") }
            if let first = picks.first ?? due.first { plain.append("A good place to start: \(first.nextStep?.text ?? first.title).") }
        } else {
            let done = self.done(on: day)
            let todosDone = done.filter { $0.kind == .todo }
            let emails = done.filter { $0.kind == .email }
            facts.append("Finished to-dos: " + (todosDone.isEmpty ? "none" : todosDone.prefix(8).map(\.title).joined(separator: "; ")))
            if !emails.isEmpty { facts.append("Emails dealt with: \(emails.count)") }
            let focus = focusedTime(on: day)
            if focus >= 60 { facts.append("Focus time: \(duration(focus))") }
            let open = DayRhythm.shared.picks(on: day).filter { !$0.done }
            if !open.isEmpty { facts.append("Picks still open: " + open.map(\.title).joined(separator: "; ")) }
            if !meetings.isEmpty { facts.append("Today's calendar had: " + meetings.prefix(6).map(\.title).joined(separator: ", ")) }
            let next = cal.date(byAdding: .day, value: 1, to: day)!
            let tomorrow = events.filter { cal.isDate($0.start, inSameDayAs: next) && !$0.allDay && !RoutineStore.shared.isRoutine($0) }
                .sorted { $0.start < $1.start }
            if let first = tomorrow.first {
                facts.append("Tomorrow: \(tomorrow.count) event\(tomorrow.count == 1 ? "" : "s"), first is \(first.title) at \(time(first.start))")
            } else {
                facts.append("Tomorrow: nothing on the calendar")
            }
            let waitingCount = CalmMail.shared.waiting.values.filter { $0.repliedAt == nil }.count
            if waitingCount > 0 { facts.append("Still waiting on replies: \(waitingCount)") }

            plain.append(todosDone.isEmpty && emails.isEmpty ? "A quieter day for to-dos, and that's OK."
                         : "You finished \(todosDone.count) to-do\(todosDone.count == 1 ? "" : "s") and dealt with \(emails.count) email\(emails.count == 1 ? "" : "s").")
            if focus >= 60 { plain.append("\(duration(focus)) of focus time.") }
            if !open.isEmpty { plain.append("\(open.count) pick\(open.count == 1 ? "" : "s") still open. Give them a day below.") }
            if let first = tomorrow.first { plain.append("Tomorrow starts with \(first.title) at \(time(first.start)).") }
        }
        return (facts.joined(separator: "\n"), plain.joined(separator: " "))
    }

    /// Focus-timer time on a given day.
    func focusedTime(on day: Date) -> TimeInterval {
        if Calendar.current.isDateInToday(day) { return PilotFocus.shared.focusedToday }
        let start = Calendar.current.startOfDay(for: day)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: start)!
        return PilotFocus.shared.records.filter { $0.end > start && $0.start < end }
            .reduce(0) { $0 + min($1.end, end).timeIntervalSince(max($1.start, start)) }
    }
}

/// The briefing card at the top of a check-in.
struct DayBriefCard: View {
    @Environment(AppModel.self) private var model
    let kind: BriefKind
    var day = Date()
    @State private var text: String?
    @State private var byAI = false
    @State private var working = false


    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: kind == .morning ? "sun.horizon" : "moon.stars").foregroundStyle(kind == .morning ? .orange : .indigo)
                Text(kind == .morning ? "Your day at a glance" : "Your day in a nutshell").font(.headline)
                Spacer()
                if working { ProgressView().controlSize(.small) }
                else {
                    Button { Task { await make(fresh: true) } } label: { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.borderless)
                        .help("Write it again with the latest calendar and to-dos")
                }
            }
            if let text {
                Text(text).font(.body).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(byAI ? "Written by Apple Intelligence on your Mac from your calendar, to-dos and mail. Nothing is sent anywhere."
                          : "A simple summary. Turn on Apple Intelligence for a friendlier one.")
                    .font(.caption2).foregroundStyle(.secondary)
            } else {
                Text(kind == .morning ? "Looking over your day…" : "Looking back over today…")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((kind == .morning ? Color.orange : Color.indigo).opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder((kind == .morning ? Color.orange : Color.indigo).opacity(0.20)))
        .shadow(color: .black.opacity(0.04), radius: 6, y: 2)
        .task { await make(fresh: false) }
    }

    private func make(fresh: Bool) async {
        // Written before the check-in opened (5.5), or in the last hour: shown straight away.
        if !fresh, let saved = DayBriefCache.saved(kind, day: day) {
            text = saved.text
            byAI = saved.ai
            return
        }
        working = true
        defer { working = false }
        let made = await DayBriefCache.make(kind, day: day, model: model)
        text = made.text
        byAI = made.ai
    }
}

// MARK: - Writing the briefing ahead of time (5.5)

/// The briefing is written a few minutes before a check-in is due (and the check-in waits for it),
/// so it's already there when the window opens instead of you waiting for it.
enum DayBriefCache {
    static func key(_ kind: BriefKind, _ day: Date) -> String { "brief|\(kind.rawValue)|\(DayRhythm.dayKey(day))" }

    /// A briefing written in the last hour.
    static func saved(_ kind: BriefKind, day: Date) -> (text: String, ai: Bool)? {
        guard let saved = UserDefaults.standard.dictionary(forKey: key(kind, day)),
              let t = saved["text"] as? String, !t.isEmpty,
              let at = saved["at"] as? Date, Date().timeIntervalSince(at) < 3600 else { return nil }
        return (t, saved["ai"] as? Bool ?? false)
    }

    /// Writes it (Apple Intelligence, or the plain version) and saves it.
    @MainActor static func make(_ kind: BriefKind, day: Date, model: AppModel) async -> (text: String, ai: Bool) {
        let (facts, plain) = model.briefFacts(kind: kind, day: day)
        let out: (text: String, ai: Bool)
        if let ai = await TaskWriter.dayBrief(kind: kind, facts: facts) { out = (ai, true) } else { out = (plain, false) }
        UserDefaults.standard.set(["text": out.text, "at": Date(), "ai": out.ai], forKey: key(kind, day))
        return out
    }
}
