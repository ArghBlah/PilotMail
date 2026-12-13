import Foundation
import SwiftUI
import SwiftData

/// Everything you can *do*: Mail Pilot-style actions, merging, to-dos, tags, projects, sending, calendar edits.
extension AppModel {

    // MARK: - Conversation records

    @discardableResult
    func meta(_ conversation: Conversation) -> ConversationMeta {
        if let m = metas[conversation.id] { return m }
        let m = ConversationMeta(key: conversation.id)
        m.cachedTitle = conversation.title
        m.cachedFrom = conversation.from
        context?.insert(m)
        metas[conversation.id] = m
        save()
        return m
    }

    /// Applies a Gmail label change to every thread in the conversation.
    func relabel(_ conversation: Conversation, add: [String] = [], remove: [String] = []) async {
        await relabel(key: conversation.id, add: add, remove: remove)
    }

    /// (8.3) The same, by the conversation's key, for when only the key is known (Send & Archive from a search).
    func relabel(key conversationKey: String, add: [String] = [], remove: [String] = []) async {
        for key in memberKeys(conversationKey) {
            guard let svc = mail(forKey: key) else { continue }
            let threadID = String(key.split(separator: "|").last ?? "")
            let account = String(key.split(separator: "|").first ?? "")
            do {
                var addIDs: [String] = [], removeIDs: [String] = []
                for name in add { addIDs.append(try await resolve(name, account)) }
                for name in remove { removeIDs.append(try await resolve(name, account)) }
                try await svc.modify(threadID, add: addIDs, remove: removeIDs)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    /// "INBOX"/"UNREAD" pass through; the app's own label names become IDs; anything else is already an ID.
    private func resolve(_ name: String, _ account: String) async throws -> String {
        if name == Config.reminderLabelName || name == Config.setAsideLabelName {
            return try await systemLabel(name, for: account)
        }
        return name
    }

    /// Takes a conversation off the lists it no longer belongs in.
    /// `leavesFolder` is true when the action also removes it from whatever folder you're browsing
    /// (delete, spam); archiving only removes it from a folder if that folder is the Inbox.
    private func removeLocally(_ conversation: Conversation, leavesFolder: Bool = false) {
        let ids = Set(memberKeys(conversation.id))
        inboxThreads.removeAll { ids.contains($0.id) }
        reminderThreads.removeAll { ids.contains($0.id) }
        setAsideThreads.removeAll { ids.contains($0.id) }
        if leavesFolder || currentFolder?.labelID == "INBOX" {
            folderThreads.removeAll { ids.contains($0.id) }
        }
        if leavesFolder, var r = searchResults { r.removeAll { ids.contains($0.id) }; searchResults = r }
    }

    // MARK: - Undo snapshot & restore (9.3)

    private struct MailSnapshot {
        let conversation: Conversation
        let memberIDs: [String]
        let threads: [MailThread]
        let wasInInbox: Bool
        let wasInReminders: Bool
        let wasInSetAside: Bool
        let setAside: Bool
        let remindAt: Date?
        let completed: Bool
        let completedAt: Date?
    }

    private func snapshot(_ c: Conversation) -> MailSnapshot {
        let keys = memberKeys(c.id)
        let idSet = Set(keys)
        let m = metas[c.id]
        let inInbox = inboxThreads.contains { idSet.contains($0.id) }
        let inRem = reminderThreads.contains { idSet.contains($0.id) }
        let inAside = setAsideThreads.contains { idSet.contains($0.id) }
        let found = (inboxThreads + reminderThreads + setAsideThreads).filter { idSet.contains($0.id) }
        return MailSnapshot(
            conversation: c,
            memberIDs: keys,
            threads: found.isEmpty ? c.threads : found,
            wasInInbox: inInbox,
            wasInReminders: inRem,
            wasInSetAside: inAside,
            setAside: m?.setAside ?? false,
            remindAt: m?.remindAt,
            completed: m?.completed ?? false,
            completedAt: m?.completedAt
        )
    }

    private func restore(_ snap: MailSnapshot, untrash: Bool = false, removeLabels: [String] = [], addLabels: [String] = []) async -> Bool {
        let c = snap.conversation
        let m = meta(c)
        m.setAside = snap.setAside
        m.remindAt = snap.remindAt
        m.completed = snap.completed
        m.completedAt = snap.completedAt
        save()

        if let r = snap.remindAt, r > Date() {
            Notifier.schedule(id: "conv|\(c.id)", title: "Reminder: \(c.from)", body: c.title, at: r, level: .normal, group: .mail)
        } else {
            Notifier.cancel(id: "conv|\(c.id)")
        }

        removeLocally(c)
        if snap.wasInInbox { inboxThreads = snap.threads + inboxThreads.filter { !snap.memberIDs.contains($0.id) } }
        if snap.wasInReminders { reminderThreads = snap.threads + reminderThreads.filter { !snap.memberIDs.contains($0.id) } }
        if snap.wasInSetAside { setAsideThreads = snap.threads + setAsideThreads.filter { !snap.memberIDs.contains($0.id) } }

        if untrash {
            for key in snap.memberIDs {
                guard let svc = mail(forKey: key) else { continue }
                let tid = String(key.split(separator: "|").last ?? "")
                do { try await svc.untrash(tid) }
                catch { errorMessage = error.localizedDescription; return false }
            }
        }

        var add = addLabels
        var rem = removeLabels
        if snap.wasInInbox && !add.contains("INBOX") { add.append("INBOX") }
        if !snap.wasInInbox && !rem.contains("INBOX") { rem.append("INBOX") }
        if snap.wasInReminders && !add.contains(Config.reminderLabelName) { add.append(Config.reminderLabelName) }
        if !snap.wasInReminders && !rem.contains(Config.reminderLabelName) { rem.append(Config.reminderLabelName) }
        if snap.wasInSetAside && !add.contains(Config.setAsideLabelName) { add.append(Config.setAsideLabelName) }
        if !snap.wasInSetAside && !rem.contains(Config.setAsideLabelName) { rem.append(Config.setAsideLabelName) }

        await relabel(c, add: add, remove: rem)
        return true
    }

    // MARK: - Archive, spam, unread

    /// Archive: out of the inbox, kept in All Mail. Doesn't mark it "completed". (E)
    func archive(_ c: Conversation, recordUndo: Bool = true) async {
        let snap = recordUndo ? snapshot(c) : nil
        let m = meta(c)
        m.setAside = false; m.remindAt = nil
        save()
        Notifier.cancel(id: "conv|\(c.id)")
        removeLocally(c)
        await relabel(c, remove: ["INBOX", Config.reminderLabelName, Config.setAsideLabelName])
        if let snap {
            UndoHistory.shared.record("Archived “\(c.title)”") { [weak self] in
                await self?.restore(snap) ?? false
            }
        }
    }

    /// Report spam: moves it to Gmail's Spam folder, which also trains Gmail's filter. (!)
    func spam(_ c: Conversation, recordUndo: Bool = true) async {
        let snap = recordUndo ? snapshot(c) : nil
        SpamFilter.shared.learn(c.threads, spam: true)        // (5.1) Pilot Mail's own filter learns too
        Notifier.cancel(id: "conv|\(c.id)")
        removeLocally(c, leavesFolder: true)
        await relabel(c, add: ["SPAM"], remove: ["INBOX", Config.reminderLabelName, Config.setAsideLabelName])
        if let snap {
            UndoHistory.shared.record("Reported spam “\(c.title)”") { [weak self] in
                SpamFilter.shared.notSpam(c)
                return await self?.restore(snap, removeLabels: ["SPAM"]) ?? false
            }
        }
    }

    /// Mark as unread / read. (U)
    func setUnread(_ c: Conversation, _ unread: Bool) async {
        setUnreadLocally(c, unread: unread)
        if unread { await relabel(c, add: ["UNREAD"]) } else { await relabel(c, remove: ["UNREAD"]) }
    }

    // MARK: - The action bar

    /// Complete: done with it. Archives in Gmail. (Space)
    func complete(_ c: Conversation, recordUndo: Bool = true) async {
        let snap = recordUndo ? snapshot(c) : nil
        let m = meta(c)
        m.completed = true; m.completedAt = Date(); m.setAside = false; m.remindAt = nil
        save()
        SpamFilter.shared.learnHandled(c.threads)            // (5.1) you dealt with it: real mail
        Notifier.cancel(id: "conv|\(c.id)")
        removeLocally(c)
        await relabel(c, remove: ["INBOX", Config.reminderLabelName, Config.setAsideLabelName])
        if let snap {
            UndoHistory.shared.record("Completed “\(c.title)”") { [weak self] in
                await self?.restore(snap) ?? false
            }
        }
    }

    /// Set Aside: out of the inbox, no date, waiting in the Set Aside tab. (S)
    func setAside(_ c: Conversation, recordUndo: Bool = true) async {
        let snap = recordUndo ? snapshot(c) : nil
        let m = meta(c)
        m.setAside = true; m.remindAt = nil; m.completed = false
        save()
        SpamFilter.shared.learnHandled(c.threads)
        Notifier.cancel(id: "conv|\(c.id)")
        removeLocally(c)
        setAsideThreads += c.threads
        await relabel(c, add: [Config.setAsideLabelName], remove: ["INBOX", Config.reminderLabelName])
        if let snap {
            UndoHistory.shared.record("Set aside “\(c.title)”") { [weak self] in
                await self?.restore(snap) ?? false
            }
        }
    }

    /// Remind: out of the inbox until a date, then it comes back unread. (R, or 1–9 for days)
    func remind(_ c: Conversation, at date: Date, recordUndo: Bool = true) async {
        let snap = recordUndo ? snapshot(c) : nil
        let m = meta(c)
        m.remindAt = date; m.setAside = false; m.completed = false
        m.cachedTitle = c.title; m.cachedFrom = c.from
        save()
        SpamFilter.shared.learnHandled(c.threads)
        Notifier.schedule(id: "conv|\(c.id)", title: "Reminder: \(c.from)", body: c.title, at: date, level: .normal, group: .mail)
        removeLocally(c)
        reminderThreads += c.threads
        await relabel(c, add: [Config.reminderLabelName], remove: ["INBOX", Config.setAsideLabelName])
        if let snap {
            UndoHistory.shared.record("Reminder set for “\(c.title)”") { [weak self] in
                await self?.restore(snap) ?? false
            }
        }
    }

    /// Back to the inbox (undoes Set Aside / Remind / Complete / Archive, and rescues mail from Spam or Trash).
    func moveToInbox(_ c: Conversation, recordUndo: Bool = true) async {
        let snap = recordUndo ? snapshot(c) : nil
        let m = meta(c)
        m.remindAt = nil; m.setAside = false; m.completed = false
        MuteStore.shared.unmute(c)                            // (5.3) back in the inbox: no longer muted
        save()
        Notifier.cancel(id: "conv|\(c.id)")
        let wasInSpamOrTrash = ["SPAM", "TRASH"].contains(currentFolder?.labelID ?? "")
        // (5.1) Rescued from Spam, or a "Probably spam" you moved back: real mail.
        if currentFolder?.labelID == "SPAM" || SpamFilter.shared.isSuspect(c) { SpamFilter.shared.notSpam(c) }
        removeLocally(c, leavesFolder: wasInSpamOrTrash)
        inboxThreads += c.threads
        await relabel(c, add: ["INBOX"], remove: [Config.reminderLabelName, Config.setAsideLabelName, "SPAM", "TRASH"])
        if let snap {
            UndoHistory.shared.record("Moved “\(c.title)” to Inbox") { [weak self] in
                await self?.restore(snap) ?? false
            }
        }
    }

    /// Delete: moves to Gmail's Trash (recoverable there for 30 days). (Delete key)
    func delete(_ c: Conversation, recordUndo: Bool = true) async {
        let snap = recordUndo ? snapshot(c) : nil
        removeLocally(c, leavesFolder: true)
        Notifier.cancel(id: "conv|\(c.id)")
        for key in memberKeys(c.id) {
            guard let svc = mail(forKey: key) else { continue }
            do { try await svc.trash(String(key.split(separator: "|").last ?? "")) }
            catch { errorMessage = error.localizedDescription }
        }
        if let snap {
            UndoHistory.shared.record("Deleted “\(c.title)”") { [weak self] in
                await self?.restore(snap, untrash: true) ?? false
            }
        }
    }

    /// Folder: files it under a Gmail label and archives it. (F)
    func file(_ c: Conversation, labelID: String, recordUndo: Bool = true) async {
        let snap = recordUndo ? snapshot(c) : nil
        let m = meta(c)
        m.completed = true
        save()
        removeLocally(c)
        await relabel(c, add: [labelID], remove: ["INBOX", Config.reminderLabelName, Config.setAsideLabelName])
        if let snap {
            UndoHistory.shared.record("Filed “\(c.title)”") { [weak self] in
                await self?.restore(snap, removeLabels: [labelID]) ?? false
            }
        }
    }

    /// List: assigns the conversation to a project. (L)
    func assign(_ c: Conversation, project: Project?) {
        meta(c).projectID = project?.id
        // To-dos from this conversation without a project follow along.
        for t in openTodos(for: c.id) where t.projectID == nil { t.projectID = project?.id }
        save()
    }

    func toggleTag(_ c: Conversation, _ tag: PilotTag) {
        let m = meta(c)
        if m.tagIDs.contains(tag.id) { m.tagIDs.removeAll { $0 == tag.id } } else { m.tagIDs.append(tag.id) }
        save()
    }

    /// Runs every minute and before each refresh: reminders whose time has come go back to the inbox.
    @discardableResult
    func wakeReminders() async -> Bool {
        let due = metas.values.filter { ($0.remindAt ?? .distantFuture) <= Date() }
        guard !due.isEmpty else { return false }
        guard !wakingReminders else { return false }
        wakingReminders = true
        defer { wakingReminders = false }
        var woke = false
        for m in due {
            // The reminder is only cleared once the mail is really back in the inbox. If you're offline,
            // it stays set and tries again next minute (instead of getting stuck in Upcoming for good).
            var ok = true
            for key in memberKeys(m.key) {
                // (8.3) An account that is not connected yet (just after launch) can not bring it back: try again next
                // minute, rather than clearing the reminder and leaving the mail out of the Inbox.
                guard let svc = mail(forKey: key) else { ok = false; continue }
                let account = String(key.split(separator: "|").first ?? "")
                let threadID = String(key.split(separator: "|").last ?? "")
                do {
                    let label = try await systemLabel(Config.reminderLabelName, for: account)
                    try await svc.modify(threadID, add: ["INBOX", "UNREAD"], remove: [label])
                } catch {
                    ok = false
                    errorMessage = "Couldn't bring back a reminder yet (will retry): \(error.localizedDescription)"
                }
            }
            if ok { m.remindAt = nil; woke = true }
        }
        save()
        return woke
    }

    // MARK: - Merging conversations

    /// Shows several conversations as one. Gmail is not changed.
    func merge(_ list: [Conversation], title: String? = nil) {
        guard list.count > 1 else { return }
        var keys: [String] = []
        for c in list { for k in memberKeys(c.id) where !keys.contains(k) { keys.append(k) } }
        let oldGroups = groups.filter { g in list.contains { $0.id == g.id } }
        let oldest = list.min { $0.date < $1.date }!
        let group = MergeGroup(title: title ?? oldest.title, memberKeys: keys)
        context?.insert(group)
        // Carry over project and tags from the first conversation that has them.
        let gm = ConversationMeta(key: group.id)
        if let src = list.compactMap({ metas[$0.id] }).first {
            gm.projectID = src.projectID; gm.tagIDs = src.tagIDs; gm.notes = src.notes
        }
        context?.insert(gm)
        metas[group.id] = gm
        for g in oldGroups { context?.delete(g) }
        groups.removeAll { g in oldGroups.contains { $0.id == g.id } }
        groups.append(group)
        save()
    }

    func unmerge(_ conversationKey: String) {
        guard let g = groups.first(where: { $0.id == conversationKey }) else { return }
        context?.delete(g)
        groups.removeAll { $0.id == conversationKey }
        save()
    }

    func renameGroup(_ conversationKey: String, to title: String) {
        groups.first { $0.id == conversationKey }?.title = title
        save()
    }

    /// Removes one thread from a merged group (it shows on its own again).
    func detach(threadKey: String, from conversationKey: String) {
        guard let g = groups.first(where: { $0.id == conversationKey }) else { return }
        g.memberKeys.removeAll { $0 == threadKey }
        if g.memberKeys.count < 2 { unmerge(conversationKey) } else { save() }
    }

    // MARK: - To-dos

    @discardableResult
    func addTodo(title: String, notes: String = "", priority: Priority = .normal, due: Date? = nil, remind: Date? = nil,
                 tagIDs: [String] = [], projectID: String? = nil,
                 conversation: Conversation? = nil, message: MailMessage? = nil) -> TodoItem {
        let t = TodoItem(title: title)
        t.notes = notes
        t.priority = priority
        t.dueDate = due
        t.remindAt = remind
        t.tagIDs = tagIDs
        if let conversation {
            // Tie it to the exact thread the message is in (so merging/unmerging never loses it).
            t.conversationKey = message.map { "\($0.account)|\($0.threadID)" } ?? conversation.latest.id
            t.conversationTitle = conversation.title
            t.account = message?.account ?? conversation.latest.account
            t.projectID = projectID ?? metas[conversation.id]?.projectID
        } else {
            t.projectID = projectID
        }
        t.messageID = message?.id
        context?.insert(t)
        todos.append(t)
        save()
        scheduleTodo(t)
        // To-dos from an email get a summary and the key details in their notes (in the background).
        if t.conversationKey != nil, UserDefaults.standard.object(forKey: "autoEmailNotes") as? Bool ?? true {
            Task { await EmailNotes.shared.fill(t, model: self) }
        }
        return t
    }

    func toggleDone(_ t: TodoItem, recordUndo: Bool = true) {
        let snap = recordUndo ? TodoDTO(t) : nil
        t.done.toggle()
        t.doneAt = t.done ? Date() : nil
        if t.done { spawnNextRepeat(of: t) }
        save()
        scheduleTodo(t)
        if let snap {
            let label = t.done ? "Completed “\(t.title)”" : "Reopened “\(t.title)”"
            UndoHistory.shared.record(label) { [weak self] in
                snap.apply(to: t)
                self?.save()
                self?.scheduleTodo(t)
                return true
            }
        }
    }


    func scheduleTodo(_ t: TodoItem) {
        if let r = t.remindAt, !t.done {
            Notifier.schedule(id: "todo-remind|\(t.id)", title: "To-do reminder", body: t.title, at: r, level: .urgent, group: .todos)
        } else { Notifier.cancel(id: "todo-remind|\(t.id)") }
        if let d = t.dueDate, !t.done {
            Notifier.schedule(id: "todo-due|\(t.id)", title: "Due now", body: t.title, at: d, level: .urgent, group: .todos)
        } else { Notifier.cancel(id: "todo-due|\(t.id)") }
    }

    /// Finds the conversation a to-do came from (in any loaded list).
    func conversation(for todo: TodoItem) -> Conversation? {
        guard let key = todo.conversationKey else { return nil }
        let all = conversations(from: inboxThreads + reminderThreads + setAsideThreads + folderThreads + (searchResults ?? []))
        let target = groupKey(for: key) ?? key
        return all.first { $0.id == target }
    }

    /// Jumps to a to-do's conversation inside Pilot Mail. If it isn't in a loaded list (older mail,
    /// archived, another folder), it's fetched and shown on its own. Gmail on the web is only a last resort.
    func open(_ todo: TodoItem) {
        guard let key = todo.conversationKey else { return }
        openConversation(key: key, title: todo.conversationTitle)
    }

    /// Jumps to any conversation by key (used by to-dos and the Attachment Hub).
    /// Switches to the matching list if loaded, or fetches and displays it as a focused conversation.
    func openConversation(key: String, title: String = "") {
        let target = groupKey(for: key) ?? key
        let ids = Set(memberKeys(target))
        showMailRequest += 1
        if inboxThreads.contains(where: { ids.contains($0.id) }) { mailFilter = .inbox }
        else if reminderThreads.contains(where: { ids.contains($0.id) }) { mailFilter = .upcoming }
        else if setAsideThreads.contains(where: { ids.contains($0.id) }) { mailFilter = .setAside }
        else {
            Task { await openUnlisted(key: key, title: title) }
            return
        }
        closeFolder()
        searchResults = nil
        focusConversation = target
    }

    /// Fetches a conversation that isn't in any loaded list and shows it as a one-item list.
    private func openUnlisted(key: String, title: String) async {
        let parts = key.split(separator: "|").map(String.init)
        guard parts.count == 2 else { return }
        let msgs: [MailMessage]
        if let cached = messageCache[key] ?? MessageCache.load(key), !cached.isEmpty {
            msgs = cached
        } else if let fetched = await downloadMessagesFor(key: key), !fetched.isEmpty {
            msgs = fetched
        } else {
            // Couldn't reach it (deleted, or offline): fall back to the web.
            if let a = account(parts[0]), a.isIMAP { NSWorkspace.shared.open(a.webMailURL) }
            else if let url = URL(string: "https://mail.google.com/mail/?authuser=\(parts[0])#all/\(parts[1])") { NSWorkspace.shared.open(url) }
            return
        }
        messageCache[key] = msgs
        let first = msgs.first!, last = msgs.last!
        var people: [String] = []
        for m in msgs where !people.contains(m.fromName) { people.append(m.fromName) }
        let thread = MailThread(account: parts[0], threadID: parts[1],
                                subject: first.subject.isEmpty ? (title.isEmpty ? "(no subject)" : title) : first.subject,
                                from: last.fromName, participants: people, snippet: "",
                                date: last.date, unread: msgs.contains(where: \.unread),
                                messageCount: msgs.count, labelIDs: [])
        closeFolder()
        // Shown like a search result, with its subject in the search box: clear the box to go back to your inbox.
        searchText = thread.subject
        highlightTerms = []          // opened from a to-do, not a search: nothing to highlight
        searchResults = [thread]
        focusConversation = groupKey(for: key) ?? key
    }

    // MARK: - Tags & projects

    @discardableResult
    func createTag(_ name: String, colorHex: String) -> PilotTag {
        if let existing = tags.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return existing }
        let t = PilotTag(name: name, colorHex: colorHex)
        context?.insert(t)
        tags.append(t)
        tags.sort { $0.name.lowercased() < $1.name.lowercased() }
        save()
        return t
    }

    func deleteTag(_ tag: PilotTag) {
        for m in metas.values { m.tagIDs.removeAll { $0 == tag.id } }
        for t in todos { t.tagIDs.removeAll { $0 == tag.id } }
        tags.removeAll { $0.id == tag.id }
        context?.delete(tag)
        save()
    }

    @discardableResult
    func createProject(_ name: String, colorHex: String) -> Project {
        let p = Project(name: name, colorHex: colorHex)
        context?.insert(p)
        projects.append(p)
        projects.sort { $0.name.lowercased() < $1.name.lowercased() }
        save()
        return p
    }

    func deleteProject(_ p: Project) {
        for m in metas.values where m.projectID == p.id { m.projectID = nil }
        for t in todos where t.projectID == p.id { t.projectID = nil }
        projects.removeAll { $0.id == p.id }
        context?.delete(p)
        save()
    }

    func tag(_ id: String) -> PilotTag? { tags.first { $0.id == id } }
    func project(_ id: String?) -> Project? { id.flatMap { pid in projects.first { $0.id == pid } } }

    // MARK: - Sending mail

    func send(from account: String, to: String, cc: String, bcc: String, subject: String, body: String, html: String? = nil,
              replyingTo: MailMessage?, attachments: [MIME.OutgoingAttachment]) async -> Bool {
        guard let svc = mail(account) else { errorMessage = "Not signed in to \(account)"; return false }
        let raw = MIME.build(from: account, to: to, cc: cc, bcc: bcc, subject: subject, body: body, html: html,
                             inReplyTo: replyingTo?.messageIDHeader, references: replyingTo?.references,
                             attachments: attachments)
        do {
            try await svc.send(raw: raw, threadID: replyingTo?.threadID)
            if let r = replyingTo {
                messageCache["\(r.account)|\(r.threadID)"] = nil
                MessageCache.remove("\(r.account)|\(r.threadID)")
            }
            return true
        } catch {
            errorMessage = "Couldn't send: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Calendar editing

    struct EditableCalendar: Identifiable {
        let account: String
        let cal: CalListEntry
        var id: String { "\(account)|\(cal.id)" }
        var accountLabel: String { account == AppleCalendar.accountKey ? "Apple Calendar" : account }
    }

    var editableCalendars: [EditableCalendar] {
        let google = accounts.flatMap { a in
            (calendars[a.email] ?? []).filter(\.canEdit).map { EditableCalendar(account: a.email, cal: $0) }
        }
        let apple = appleCalendars.filter(\.editable).map { c in
            EditableCalendar(account: AppleCalendar.accountKey,
                             cal: CalListEntry(id: c.id, summary: "\(c.title) (\(c.source))", summaryOverride: nil,
                                               backgroundColor: c.colorHex, accessRole: "owner", selected: nil))
        }
        return google + apple
    }

    /// Adds or changes an event. (8.6) Says whether it worked, so a time block is only remembered once
    /// it's really on your calendar.
    @discardableResult
    func saveEvent(account: String, calendarID: String, eventID: String?, title: String,
                   start: Date, end: Date, allDay: Bool, location: String, notes: String,
                   recordUndo: Bool = true) async -> Bool {
        let previous = (recordUndo && eventID != nil) ? events.first { $0.eventID == eventID && $0.account == account } : nil
        if account == AppleCalendar.accountKey {
            do {
                try AppleCalendar.save(calendarID: calendarID, eventID: eventID, title: title, start: start, end: end,
                                       allDay: allDay, location: location, notes: notes)
                await refresh()
                if let prev = previous {
                    UndoHistory.shared.record("Edited “\(title)”") { [weak self] in
                        await self?.saveEvent(account: prev.account, calendarID: prev.calendarID, eventID: prev.eventID,
                                              title: prev.title, start: prev.start, end: prev.end, allDay: prev.allDay,
                                              location: prev.location, notes: prev.notes, recordUndo: false) ?? false
                    }
                }
                return true
            } catch {
                errorMessage = "Apple Calendar: \(error.localizedDescription)"
                return false
            }
        }
        guard let c = clients[account] else {
            errorMessage = "Couldn't save the event: \(account) isn't signed in. Check Settings → Accounts."
            return false
        }
        let body = CalendarAPI.body(title: title, start: start, end: end, allDay: allDay, location: location, notes: notes)
        do {
            if let eventID { try await CalendarAPI(client: c).update(calendarID: calendarID, eventID: eventID, body) }
            else { try await CalendarAPI(client: c).create(calendarID: calendarID, body) }
            await refresh()
            if let prev = previous {
                UndoHistory.shared.record("Edited “\(title)”") { [weak self] in
                    await self?.saveEvent(account: prev.account, calendarID: prev.calendarID, eventID: prev.eventID,
                                          title: prev.title, start: prev.start, end: prev.end, allDay: prev.allDay,
                                          location: prev.location, notes: prev.notes, recordUndo: false) ?? false
                }
            }
            return true
        } catch {
            errorMessage = "Couldn't save the event: \(error.localizedDescription)"
            return false
        }
    }

    func deleteEvent(_ ev: CalEvent, recordUndo: Bool = true) async {
        do {
            if ev.account == AppleCalendar.accountKey {
                try AppleCalendar.delete(eventID: ev.eventID)
            } else {
                guard let c = clients[ev.account] else { return }
                try await CalendarAPI(client: c).delete(calendarID: ev.calendarID, eventID: ev.eventID)
            }
            events.removeAll { $0.id == ev.id }
            if recordUndo {
                UndoHistory.shared.record("Deleted “\(ev.title)”") { [weak self] in
                    await self?.saveEvent(account: ev.account, calendarID: ev.calendarID, eventID: nil,
                                          title: ev.title, start: ev.start, end: ev.end, allDay: ev.allDay,
                                          location: ev.location, notes: ev.notes, recordUndo: false) ?? false
                }
            }
        } catch { errorMessage = error.localizedDescription }
    }

    // MARK: - Ticking off calendar events

    func isCompleted(_ ev: CalEvent) -> Bool { completedEvents["e|\(ev.id)"] != nil }

    func toggleCompleted(_ ev: CalEvent) {
        let key = "e|\(ev.id)"
        if completedEvents[key] != nil { completedEvents[key] = nil }
        else {
            completedEvents[key] = CompletedEvent(key: key, title: ev.title, start: ev.start,
                                                  calendarName: ev.calendarName, completedAt: Date())
        }
    }

    // MARK: - Completed & deleted to-dos

    /// Deleting is reversible: the to-do moves to Recently Deleted.
    func deleteTodo(_ t: TodoItem, recordUndo: Bool = true) {
        let snap = recordUndo ? TodoDTO(t) : nil
        Notifier.cancel(id: "todo-remind|\(t.id)")
        Notifier.cancel(id: "todo-due|\(t.id)")
        t.deletedAt = Date()
        save()
        if let snap {
            UndoHistory.shared.record("Deleted “\(t.title)”") { [weak self] in
                snap.apply(to: t)
                self?.save()
                self?.scheduleTodo(t)
                return true
            }
        }
    }

    /// Brings back a deleted or cleared to-do.
    func restore(_ t: TodoItem) {
        t.deletedAt = nil
        t.clearedAt = nil
        save()
        scheduleTodo(t)
    }

    /// Removes it for good (only from Recently Deleted).
    func deleteForever(_ t: TodoItem) {
        todos.removeAll { $0.id == t.id }
        context?.delete(t)
        save()
    }

    func emptyRecentlyDeleted() {
        for t in todos where t.deletedAt != nil { context?.delete(t) }
        todos.removeAll { $0.deletedAt != nil }
        save()
    }

    /// How many finished items are still showing (crossed out) in your lists and the Cascade.
    var completedToClear: Int {
        todos.filter { $0.isLive && $0.done }.count + completedEvents.values.filter { $0.clearedAt == nil }.count
    }

    /// "Clear Completed": moves crossed-out items to the Completed list, where you can look back or restore them.
    func clearCompleted() {
        let now = Date()
        for t in todos where t.isLive && t.done { t.clearedAt = now }
        save()
        var updated = completedEvents
        for (k, v) in updated where v.clearedAt == nil { updated[k]?.clearedAt = now }
        completedEvents = updated
    }

    /// Puts a cleared calendar tick back in the Cascade (or un-ticks it entirely).
    func restoreEvent(_ key: String, untick: Bool) {
        if untick { completedEvents[key] = nil } else { completedEvents[key]?.clearedAt = nil }
    }

    /// Ticked-off events stay in the Cascade until cleared.
    func isCleared(_ ev: CalEvent) -> Bool { completedEvents["e|\(ev.id)"]?.clearedAt != nil }
}
