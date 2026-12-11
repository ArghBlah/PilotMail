import SwiftUI
import EventKit

// MARK: - Notes to yourself on Mac (9.3)
//
// Emails from your own addresses (default: eriksr@gmail.com, erik@sebellin-ross.com) addressed only to your
// own accounts leave the Inbox and appear in the Notes tab.
// If the subject (or first body line) starts with "to do", Pilot Mail creates a to-do and archives the email.
// If it starts with "calendar", Pilot Mail creates an event in Apple Calendar (default: iCloud › Work) and archives it.

@MainActor @Observable
final class SelfNotes {
    static let shared = SelfNotes()

    var log: [NoteLogEntry] = []
    /// Thread IDs of "calendar" notes where no date could be found (so the Notes tab shows a "Finish…" button).
    var datelessCalendarNotes: Set<String> = []
    /// Event prefill triggered when the user clicks "Finish…" on a dateless calendar note.
    var pendingEventPrefill: EventPrefill?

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

    func isNote(_ t: MailThread, model: AppModel) -> Bool {
        let myAccounts = Set(model.accounts.map(\.email))
        return SelfNoteRules.isNote(t, myAccounts: myAccounts)
    }

    /// Inspects newly loaded inbox threads and kicks off automatic to-do / calendar creation for command notes.
    func process(_ threads: [MailThread], model: AppModel) {
        guard SelfNoteRules.isOn else { return }
        let myAccounts = Set(model.accounts.map(\.email))
        for t in threads where SelfNoteRules.isNote(t, myAccounts: myAccounts) {
            let dedupeKey = (t.messageID?.isEmpty == false ? t.messageID! : t.id).lowercased()
            if handledIDs.contains(dedupeKey) || inFlight.contains(dedupeKey) { continue }
            if let doneID = doneLabelCache[t.account], t.labelIDs.contains(doneID) {
                rememberHandled(dedupeKey)
                continue
            }
            // Quick check: if subject has a real non-command title, it's a plain note and needs no network fetch.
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

    private func handleNote(_ t: MailThread, dedupeKey: String, model: AppModel) async {
        defer { inFlight.remove(dedupeKey) }
        guard let svc = model.mail(t.account) else { return }

        // Check/resolve the claim label first so we never act twice across Mac & iPhone.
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

        // Load full body for accurate date/location/notes extraction.
        let msgs = (try? await svc.messages(threadID: t.threadID)) ?? []
        let lastMsg = msgs.last
        let extracted = lastMsg.map { NoteParser.plainText(fromHTML: $0.html) } ?? ""
        let body = (extracted.isEmpty ? t.snippet : extracted)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cmd = NoteParser.command(subject: t.subject, body: body)

        switch cmd {
        case .plain:
            return

        case .todo(let rawLine):
            await claimLabel(doneLabelID, on: t, model: model)
            rememberHandled(dedupeKey)

            let targetID = NoteParser.todoID(messageID: t.messageID, fallbackKey: t.id)
            if model.todos.contains(where: { $0.id == targetID && $0.isLive }) {
                await archiveNote(t, model: model)
                return
            }

            let when = NoteParser.when(in: rawLine) ?? NoteParser.when(in: body)
            var removeRanges: [Range<String.Index>] = []
            if let w = NoteParser.when(in: rawLine) { removeRanges.append(w.range) }
            let title = NoteParser.cleanTitle(rawLine, removing: removeRanges)
            let parsedMeta = NoteParser.tagsAndProject(in: rawLine + "\n" + body)
            let matchedTagIDs = parsedMeta.tags.compactMap { name in
                model.tags.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.id
            }
            let matchedProjectID = parsedMeta.project.flatMap { name in
                model.projects.first { !$0.archived && $0.name.caseInsensitiveCompare(name) == .orderedSame }?.id
            }

            let dueDate: Date? = when.map { w in
                w.allDay ? (Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: w.start) ?? w.start) : w.start
            }
            let conv = Conversation(id: t.id, threads: [t], title: t.subject)
            let todo = model.addTodo(
                title: title.isEmpty ? "Untitled note" : title,
                notes: body,
                due: dueDate,
                tagIDs: matchedTagIDs,
                projectID: matchedProjectID,
                conversation: conv,
                message: lastMsg
            )
            todo.id = targetID
            model.save()
            model.scheduleTodo(todo)

            await archiveNote(t, model: model)
            let summary = dueDate.map { "Due \($0.formatted(date: .abbreviated, time: .shortened))" } ?? "To-do created"
            appendLog(NoteLogEntry(date: Date(), subject: title, kind: "todo", itemID: todo.id, threadKey: t.id, summary: summary))

            UndoHistory.shared.record("Note → To-do “\(title)”") { [weak model] in
                guard let model else { return false }
                if let existing = model.todos.first(where: { $0.id == targetID }) {
                    model.deleteTodo(existing)
                }
                await model.moveToInbox(conv)
                return true
            }

        case .calendar(let rawLine):
            let whenInLine = NoteParser.when(in: rawLine)
            let when = whenInLine ?? NoteParser.when(in: body)
            guard let when else {
                datelessCalendarNotes.insert(t.id)
                return
            }

            let granted = await AppleCalendar.requestAccess()
            let targetCal = Self.targetAppleCalendar()
            guard granted, let cal = targetCal else {
                datelessCalendarNotes.insert(t.id)
                return
            }

            await claimLabel(doneLabelID, on: t, model: model)
            rememberHandled(dedupeKey)
            datelessCalendarNotes.remove(t.id)

            let eventTag = NoteParser.eventTag(messageID: t.messageID, fallbackKey: t.id)
            // Guard against duplicate creation across Mac & iPhone by checking existing Apple events within ±1 day.
            let checkFrom = when.start.addingTimeInterval(-86400)
            let checkTo = when.end.addingTimeInterval(86400)
            let existing = AppleCalendar.events(from: checkFrom, to: checkTo, hidden: [])
            if existing.contains(where: { $0.notes.contains(eventTag) }) {
                await archiveNote(t, model: model)
                return
            }

            let locInLine = NoteParser.location(in: rawLine)
            let loc = locInLine?.value ?? NoteParser.location(in: body)?.value ?? ""
            var removeRanges: [Range<String.Index>] = []
            if let w = whenInLine { removeRanges.append(w.range) }
            if let l = locInLine { removeRanges.append(l.range) }
            let title = NoteParser.cleanTitle(rawLine, removing: removeRanges)
            let notesWithTag = body.isEmpty ? eventTag : "\(body)\n\n\(eventTag)"

            let saved = await model.saveEvent(
                account: AppleCalendar.accountKey,
                calendarID: cal.id,
                eventID: nil,
                title: title.isEmpty ? "Untitled event" : title,
                start: when.start,
                end: when.end,
                allDay: when.allDay,
                location: loc,
                notes: notesWithTag
            )
            guard saved else {
                datelessCalendarNotes.insert(t.id)
                return
            }

            await archiveNote(t, model: model)
            let summary = when.allDay
                ? "\(cal.title) · \(when.start.formatted(date: .abbreviated, time: .omitted))"
                : "\(cal.title) · \(when.start.formatted(date: .abbreviated, time: .shortened))"
            appendLog(NoteLogEntry(date: Date(), subject: title, kind: "calendar", itemID: eventTag, threadKey: t.id, summary: summary))

            let conv = Conversation(id: t.id, threads: [t], title: t.subject)
            UndoHistory.shared.record("Note → Event “\(title)”") { [weak model] in
                guard let model else { return false }
                let matches = AppleCalendar.events(from: checkFrom, to: checkTo, hidden: [])
                    .filter { $0.notes.contains(eventTag) }
                for ev in matches {
                    try? AppleCalendar.delete(eventID: ev.eventID)
                }
                await model.refresh()
                await model.moveToInbox(conv)
                return true
            }
        }
    }

    private func claimLabel(_ labelID: String?, on t: MailThread, model: AppModel) async {
        guard let labelID else { return }
        let conv = Conversation(id: t.id, threads: [t], title: t.subject)
        await model.relabel(conv, add: [labelID])
    }

    private func archiveNote(_ t: MailThread, model: AppModel) async {
        let conv = Conversation(id: t.id, threads: [t], title: t.subject)
        await model.archive(conv, recordUndo: false)
    }

    private func rememberHandled(_ key: String) {
        handledIDs.insert(key)
        if handledIDs.count > 500 {
            handledIDs = Set(handledIDs.suffix(300))
        }
        UserDefaults.standard.set(Array(handledIDs), forKey: SelfNoteRules.handledKey)
    }

    private func appendLog(_ entry: NoteLogEntry) {
        log.insert(entry, at: 0)
        if log.count > 100 { log = Array(log.prefix(100)) }
        if let data = try? JSONEncoder().encode(log) {
            UserDefaults.standard.set(data, forKey: SelfNoteRules.logKey)
        }
    }

    func clearLog() {
        log.removeAll()
        UserDefaults.standard.removeObject(forKey: SelfNoteRules.logKey)
    }

    static func targetAppleCalendar() -> AppleCalendarInfo? {
        let title = SelfNoteRules.calendarTitle
        let source = SelfNoteRules.calendarSource
        let editable = AppleCalendar.calendars().filter(\.editable)
        return editable.first {
            $0.title.caseInsensitiveCompare(title) == .orderedSame
            && $0.source.caseInsensitiveCompare(source) == .orderedSame
        } ?? editable.first {
            $0.title.caseInsensitiveCompare(title) == .orderedSame
        } ?? editable.first
    }
}

// MARK: - Settings → Inbox → Notes

struct SelfNotesSettingsView: View {
    @AppStorage(SelfNoteRules.enabledKey) private var isOn = true
    @State private var addresses: [String] = SelfNoteRules.addresses
    @State private var newAddress = ""
    @State private var selectedCalKey: String = "\(SelfNoteRules.calendarSource)|\(SelfNoteRules.calendarTitle)"
    @State private var calendars: [AppleCalendarInfo] = []

    var body: some View {
        Form {
            Section {
                Toggle("Move emails from myself into Notes", isOn: $isOn)
                Text("Emails from these addresses (when sent only to your own accounts) leave the Inbox and appear in the Notes tab. Starting with “to do” creates a to-do and archives the email; starting with “calendar” creates an event and archives it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Notes to yourself")
            }

            Section("Your note addresses") {
                ForEach(addresses, id: \.self) { addr in
                    HStack {
                        Text(addr)
                        Spacer()
                        Button(role: .destructive) {
                            addresses.removeAll { $0 == addr }
                            SelfNoteRules.addresses = addresses
                        } label: {
                            Image(systemName: "trash")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                HStack {
                    TextField("Add email address…", text: $newAddress)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addAddress)
                    Button("Add", action: addAddress)
                        .disabled(!newAddress.contains("@"))
                }
            }

            Section("Calendar for “calendar” notes") {
                if calendars.isEmpty {
                    Text("Default: \(SelfNoteRules.calendarTitle) (\(SelfNoteRules.calendarSource))")
                        .foregroundStyle(.secondary)
                    Button("Load Apple Calendars") {
                        Task {
                            _ = await AppleCalendar.requestAccess()
                            calendars = AppleCalendar.calendars().filter(\.editable)
                        }
                    }
                } else {
                    Picker("Calendar", selection: $selectedCalKey) {
                        ForEach(calendars) { c in
                            Text(c.source.isEmpty ? c.title : "\(c.title) (\(c.source))")
                                .tag("\(c.source)|\(c.title)")
                        }
                    }
                    .onChange(of: selectedCalKey) { _, val in
                        let parts = val.split(separator: "|", maxSplits: 1).map(String.init)
                        if parts.count == 2 {
                            SelfNoteRules.calendarSource = parts[0]
                            SelfNoteRules.calendarTitle = parts[1]
                        }
                    }
                }
            }

            let entries = SelfNotes.shared.log
            if !entries.isEmpty {
                Section {
                    ForEach(entries.prefix(15)) { entry in
                        HStack {
                            Image(systemName: entry.kind == "calendar" ? "calendar" : "checkmark.circle")
                                .foregroundStyle(entry.kind == "calendar" ? .orange : .green)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.subject).font(.callout)
                                Text(entry.summary).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(entry.date, style: .relative).font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    Button("Clear History", role: .destructive) { SelfNotes.shared.clearLog() }
                } header: {
                    Text("Recently converted")
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            calendars = AppleCalendar.calendars().filter(\.editable)
        }
    }

    private func addAddress() {
        let clean = newAddress.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard clean.contains("@"), !addresses.contains(clean) else { return }
        addresses.append(clean)
        SelfNoteRules.addresses = addresses
        newAddress = ""
    }
}
