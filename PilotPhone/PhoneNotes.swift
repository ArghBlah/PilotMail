import SwiftUI

// MARK: - Notes to yourself on iPhone (iPhone 5.2)
//
// Mirrors Mac SelfNotes using NotesCore:
// - Emails from eriksr@gmail.com / erik@sebellin-ross.com (addressed only to your own accounts) go to Notes.
// - "to do ..." creates a to-do (with deterministic ID note|<Message-ID>) and archives the email.
// - "calendar ..." creates an event in Apple Calendar (default: iCloud › Work) when access is granted, and archives it.

@MainActor @Observable
final class PhoneNotes {
    static let shared = PhoneNotes()

    var log: [NoteLogEntry] = []
    var datelessCalendarNotes: Set<String> = []

    private var handledIDs: Set<String> = []
    private var inFlight: Set<String> = []
    private var doneLabelCache: [String: String] = [:]

    private init() {
        if let data = UserDefaults.standard.data(forKey: SelfNoteRules.logKey),
           let saved = try? JSONDecoder().decode([NoteLogEntry].self, from: data) {
            log = saved
        }
        handledIDs = Set(UserDefaults.standard.stringArray(forKey: SelfNoteRules.handledKey) ?? [])
    }

    func isNote(_ t: MailThread, myAccounts: Set<String>) -> Bool {
        SelfNoteRules.isNote(t, myAccounts: myAccounts)
    }

    func process(_ threads: [MailThread], model: PhoneModel) {
        guard SelfNoteRules.isOn else { return }
        let myAccounts = Set(model.accounts.map(\.email))
        for t in threads where SelfNoteRules.isNote(t, myAccounts: myAccounts) {
            let dedupeKey = (t.messageID?.isEmpty == false ? t.messageID! : t.id).lowercased()
            if handledIDs.contains(dedupeKey) || inFlight.contains(dedupeKey) { continue }
            if let doneID = doneLabelCache[t.account], t.labelIDs.contains(doneID) {
                rememberHandled(dedupeKey)
                continue
            }
            let cleanSubj = t.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            let hasRealSubj = !cleanSubj.isEmpty && cleanSubj.lowercased() != "(no subject)"
            let quickCmd = NoteParser.command(subject: t.subject, body: t.snippet)
            if hasRealSubj && quickCmd == .plain { continue }

            inFlight.insert(dedupeKey)
            Task { [weak self] in
                await self?.handleNote(t, dedupeKey: dedupeKey, model: model)
            }
        }
    }

    private func handleNote(_ t: MailThread, dedupeKey: String, model: PhoneModel) async {
        defer { inFlight.remove(dedupeKey) }
        guard let svc = model.mail(t.account) else { return }

        let doneLabelID: String?
        if let cached = doneLabelCache[t.account] {
            doneLabelID = cached
        } else if let resolved = try? await svc.labelID(named: SelfNoteRules.doneLabelName) {
            doneLabelCache[t.account] = resolved
            doneLabelID = resolved
        } else {
            doneLabelID = nil
        }

        if let doneLabelID, t.labelIDs.contains(doneLabelID) {
            rememberHandled(dedupeKey)
            return
        }

        let msgs = (try? await svc.messages(threadID: t.threadID)) ?? []
        let extracted = msgs.last.map { NoteParser.plainText(fromHTML: $0.html) } ?? ""
        let body = (extracted.isEmpty ? t.snippet : extracted)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cmd = NoteParser.command(subject: t.subject, body: body)

        switch cmd {
        case .plain:
            return

        case .todo(let rawLine):
            await claimLabel(doneLabelID, on: t, model: model)
            rememberHandled(dedupeKey)

            let todos = PhoneTodos.shared
            let targetID = NoteParser.todoID(messageID: t.messageID, fallbackKey: t.id)
            if todos.live.contains(where: { $0.id == targetID }) {
                model.archiveQuietly([t])
                return
            }

            let whenInLine = NoteParser.when(in: rawLine)
            let when = whenInLine ?? NoteParser.when(in: body)
            var removeRanges: [Range<String.Index>] = []
            if let w = whenInLine { removeRanges.append(w.range) }
            let title = NoteParser.cleanTitle(rawLine, removing: removeRanges)
            let meta = NoteParser.tagsAndProject(in: rawLine + "\n" + body)
            let matchedTags = meta.tags.compactMap { name in
                todos.tags.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.id
            }
            let matchedProject = meta.project.flatMap { name in
                todos.projects.first { !$0.archived && $0.name.caseInsensitiveCompare(name) == .orderedSame }?.id
            }

            var form = TodoForm()
            form.title = title.isEmpty ? "Untitled note" : title
            form.notes = body
            if let when {
                form.hasDue = true
                form.due = when.allDay ? (Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: when.start) ?? when.start) : when.start
            }
            form.tagIDs = matchedTags
            form.projectID = matchedProject
            form.conversationKey = t.id
            form.conversationTitle = t.subject
            form.account = t.account

            let created = todos.add(form)
            created.id = targetID
            todos.save()
            todos.schedule(created)

            model.archiveQuietly([t])
            let summary = form.hasDue ? "Due \(form.due.formatted(date: .abbreviated, time: .shortened))" : "To-do created"
            appendLog(NoteLogEntry(date: Date(), subject: form.title, kind: "todo", itemID: created.id, threadKey: t.id, summary: summary))

            UndoHistory.shared.record("Note → To-do “\(form.title)”") { [weak model] in
                if let existing = PhoneTodos.shared.live.first(where: { $0.id == targetID }) {
                    PhoneTodos.shared.delete(existing)
                }
                model?.moveToInbox(t)
                return true
            }

        case .calendar(let rawLine):
            let apple = PhoneAppleCalendar.shared
            // Only process calendar notes on iPhone when Apple Calendar is enabled & authorized; otherwise leave for Mac.
            guard apple.enabled && apple.hasAccess else { return }
            apple.reloadCalendars()
            guard let cal = Self.targetCalendar(apple.calendars) else { return }

            let whenInLine = NoteParser.when(in: rawLine)
            let when = whenInLine ?? NoteParser.when(in: body)
            guard let when else {
                datelessCalendarNotes.insert(t.id)
                return
            }

            await claimLabel(doneLabelID, on: t, model: model)
            rememberHandled(dedupeKey)
            datelessCalendarNotes.remove(t.id)

            let eventTag = NoteParser.eventTag(messageID: t.messageID, fallbackKey: t.id)
            let checkFrom = when.start.addingTimeInterval(-86400)
            let checkTo = when.end.addingTimeInterval(86400)
            let existing = apple.events(from: checkFrom, to: checkTo)
            if existing.contains(where: { $0.notes.contains(eventTag) }) {
                model.archiveQuietly([t])
                return
            }

            let locInLine = NoteParser.location(in: rawLine)
            let loc = locInLine?.value ?? NoteParser.location(in: body)?.value ?? ""
            var removeRanges: [Range<String.Index>] = []
            if let w = whenInLine { removeRanges.append(w.range) }
            if let l = locInLine { removeRanges.append(l.range) }
            let title = NoteParser.cleanTitle(rawLine, removing: removeRanges)
            let notesWithTag = body.isEmpty ? eventTag : "\(body)\n\n\(eventTag)"

            do {
                try apple.save(
                    calendarID: cal.id,
                    eventID: nil,
                    title: title.isEmpty ? "Untitled event" : title,
                    start: when.start,
                    end: when.end,
                    allDay: when.allDay,
                    location: loc,
                    notes: notesWithTag
                )
                await model.loadEvents()
                model.archiveQuietly([t])
                let summary = when.allDay
                    ? "\(cal.title) · \(when.start.formatted(date: .abbreviated, time: .omitted))"
                    : "\(cal.title) · \(when.start.formatted(date: .abbreviated, time: .shortened))"
                appendLog(NoteLogEntry(date: Date(), subject: title, kind: "calendar", itemID: eventTag, threadKey: t.id, summary: summary))

                UndoHistory.shared.record("Note → Event “\(title)”") { [weak model] in
                    let matches = PhoneAppleCalendar.shared.events(from: checkFrom, to: checkTo)
                        .filter { $0.notes.contains(eventTag) }
                    for ev in matches { try? PhoneAppleCalendar.shared.delete(eventID: ev.eventID) }
                    await model?.loadEvents()
                    model?.moveToInbox(t)
                    return true
                }
            } catch {
                datelessCalendarNotes.insert(t.id)
            }
        }
    }

    private func claimLabel(_ labelID: String?, on t: MailThread, model: PhoneModel) async {
        guard let labelID, let svc = model.mail(t.account) else { return }
        try? await svc.modify(t.threadID, add: [labelID], remove: [])
    }

    private func rememberHandled(_ key: String) {
        handledIDs.insert(key)
        if handledIDs.count > 500 { handledIDs = Set(handledIDs.suffix(300)) }
        UserDefaults.standard.set(Array(handledIDs), forKey: SelfNoteRules.handledKey)
    }

    private func appendLog(_ entry: NoteLogEntry) {
        log.insert(entry, at: 0)
        if log.count > 100 { log = Array(log.prefix(100)) }
        if let data = try? JSONEncoder().encode(log) {
            UserDefaults.standard.set(data, forKey: SelfNoteRules.logKey)
        }
    }

    private static func targetCalendar(_ list: [PhoneAppleCalInfo]) -> PhoneAppleCalInfo? {
        let title = SelfNoteRules.calendarTitle
        let source = SelfNoteRules.calendarSource
        let editable = list.filter(\.editable)
        return editable.first {
            $0.title.caseInsensitiveCompare(title) == .orderedSame
            && $0.source.caseInsensitiveCompare(source) == .orderedSame
        } ?? editable.first {
            $0.title.caseInsensitiveCompare(title) == .orderedSame
        } ?? editable.first
    }
}
