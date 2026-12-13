import Foundation

/// Building conversations, cross-account deduplication, sectioning, filtering, and sorting.
extension AppModel {

    /// Which merge group (if any) a thread belongs to.
    func groupKey(for threadKey: String) -> String? {
        groups.first { $0.memberKeys.contains(threadKey) }?.id
    }

    func memberKeys(_ conversationKey: String) -> [String] {
        let base = groups.first(where: { $0.id == conversationKey })?.memberKeys ?? [conversationKey]
        let twins = base.flatMap { twinsOf[$0] ?? [] }
        return twins.isEmpty ? base : base + twins.filter { !base.contains($0) }
    }

    /// Works out which conversations are the same email in another of your accounts.
    func recomputeTwins() {
        var twins: [String: [String]] = [:]
        for list in [inboxThreads, reminderThreads, setAsideThreads] where list.count > 1 {
            for (k, v) in MailDedupe.collapse(list).twins { twins[k, default: []].append(contentsOf: v) }
        }
        var hidden: [String: String] = [:]
        for (kept, copies) in twins { for c in copies { hidden[c] = kept } }
        if twins != twinsOf { twinsOf = twins }
        if hidden != hiddenTwins { hiddenTwins = hidden }
    }

    /// Lookups for building a list, made once per list instead of once per conversation,
    /// so long inboxes with lots of to-dos and merges stay quick to draw.
    struct ListIndex {
        var groupOf: [String: String] = [:]       // thread key -> its merge group
        var members: [String: [String]] = [:]     // merge group -> its thread keys
        var titles: [String: String] = [:]        // merge group -> its title
        var todos: [String: [TodoItem]] = [:]     // conversation key -> its open to-dos

        func openTodos(_ key: String) -> [TodoItem] {
            guard let m = members[key] else { return todos[key] ?? [] }
            return Set(m + [key]).flatMap { todos[$0] ?? [] }
        }
    }

    func listIndex() -> ListIndex {
        var ix = ListIndex()
        for g in groups {
            if ix.members[g.id] == nil { ix.members[g.id] = g.memberKeys; ix.titles[g.id] = g.title }
            for k in g.memberKeys where ix.groupOf[k] == nil { ix.groupOf[k] = g.id }
        }
        for t in todos where t.isLive && !t.done {
            if let k = t.conversationKey { ix.todos[k, default: []].append(t) }
        }
        return ix
    }

    /// Turns mail threads into conversations, combining merged ones.
    func conversations(from threads: [MailThread]) -> [Conversation] {
        conversations(from: threads, listIndex())
    }

    func conversations(from threads: [MailThread], _ ix: ListIndex) -> [Conversation] {
        var byKey: [String: [MailThread]] = [:]
        var order: [String] = []
        let present = hiddenTwins.isEmpty ? [] : Set(threads.map(\.id))
        for t in threads where !(hiddenTwins[t.id].map(present.contains) ?? false) {
            let key = ix.groupOf[t.id] ?? t.id
            if byKey[key] == nil { order.append(key) }
            if !(byKey[key]?.contains(where: { $0.id == t.id }) ?? false) { byKey[key, default: []].append(t) }
        }
        return order.compactMap { key in
            guard let ts = byKey[key], let newest = ts.max(by: { $0.date < $1.date }) else { return nil }
            return Conversation(id: key, threads: ts, title: ix.titles[key] ?? newest.subject)
        }
    }

    /// The list for the current tab (Inbox / Today / Set Aside / Upcoming), in sections.
    func mailSections(_ tab: MailFilter? = nil, index: ListIndex? = nil) -> [ConversationSection] {
        let ix = index ?? listIndex()
        if tab == nil, let f = currentFolder {
            let title = f.isUnified ? "\(f.name) · all accounts" : "\(f.path) · \(f.account)"
            return [ConversationSection(title: title, items: applyFilters(conversations(from: folderThreads, ix), ix))]
        }
        if tab == nil, let results = searchResults {
            return [ConversationSection(title: "\(results.count) search results", items: applyFilters(conversations(from: results, ix), ix))]
        }
        let included = Set(includedAccounts.map(\.email))
        let calm = CalmMail.shared
        let screener = Screener.shared
        func inbox() -> [Conversation] {
            conversations(from: inboxThreads.filter { t in
                guard included.contains(t.account), !calm.held.contains(t.id) else { return false }
                if SelfNotes.shared.isNote(t, model: self) { return false }
                let receipt = Receipts.shared.outOfInbox && Receipts.shared.isReceipt(t)
                let screened = screener.isOn && (screener.isWaiting(t, self) || screener.isKeptOut(t.fromAddress))
                guard screened || receipt || (calm.newslettersOutOfInbox && calm.isNewsletter(t, self)) else { return true }
                let key = ix.groupOf[t.id] ?? t.id
                return !ix.openTodos(key).isEmpty || metas[key]?.projectID != nil
            }, ix)
            .filter { !(metas[$0.id]?.isWaiting ?? false) && !(metas[$0.id]?.setAside ?? false) }
        }
        let cal = Calendar.current

        switch tab ?? mailFilter {
        case .inbox:
            return [ConversationSection(title: "Inbox", items: applyFilters(inbox(), ix))]

        case .notes:
            let notes = conversations(from: inboxThreads.filter { included.contains($0.account) && SelfNotes.shared.isNote($0, model: self) }, ix)
            return [ConversationSection(title: "Notes", items: applyFilters(notes, ix))]

        case .waiting:
            return waitingSections(included, index: ix).map { ConversationSection(title: $0.title, items: applyFilters($0.items, ix, keepOrder: true)) }

        case .screener:
            return screenerSections(included, index: ix).compactMap { s in
                let items = applyFilters(s.items, ix, keepOrder: true)
                return items.isEmpty ? nil : ConversationSection(title: s.title, items: items, screenerSender: s.screenerSender)
            }

        case .receipts:
            return receiptSections(included, index: ix).compactMap { s in
                let items = applyFilters(s.items, ix, keepOrder: true)
                return items.isEmpty ? nil : ConversationSection(title: s.title, items: items)
            }

        case .newsletters:
            return newsletterSections(included, index: ix).compactMap { s in
                let items = applyFilters(s.items, ix, keepOrder: true)
                return items.isEmpty ? nil : ConversationSection(title: s.title, items: items, newsletterSender: s.newsletterSender)
            }

        case .today:
            let now = Date()
            let pool = conversations(from: (inboxThreads + reminderThreads + setAsideThreads).filter { included.contains($0.account) }, ix)
            let dueToday = pool.filter { c in
                ix.openTodos(c.id).contains { ($0.dueDate.map { cal.isDateInToday($0) || $0 < now } ?? false) }
            }
            let backLater = pool.filter { c in
                guard let r = metas[c.id]?.remindAt else { return false }
                return r > now && cal.isDateInToday(r)
            }
            let arrived = inbox().filter { cal.isDateInToday($0.date) }
            return [
                ConversationSection(title: "To-dos due today", items: applyFilters(dueToday, ix)),
                ConversationSection(title: "Coming back later today", items: applyFilters(backLater, ix)),
                ConversationSection(title: "Arrived today", items: applyFilters(arrived, ix))
            ].filter { !$0.items.isEmpty }

        case .setAside:
            let aside = conversations(from: setAsideThreads.filter { included.contains($0.account) }, ix)
            return [ConversationSection(title: "Set aside", items: applyFilters(aside, ix))]

        case .upcoming:
            let waiting = conversations(from: reminderThreads.filter { included.contains($0.account) }, ix)
                .sorted { (metas[$0.id]?.remindAt ?? .distantFuture) < (metas[$1.id]?.remindAt ?? .distantFuture) }
            var buckets: [String: [Conversation]] = [:]
            var order: [String] = []
            for c in waiting {
                let title = dayTitle(metas[c.id]?.remindAt)
                if buckets[title] == nil { order.append(title) }
                buckets[title, default: []].append(c)
            }
            return order.map { ConversationSection(title: $0, items: applyFilters(buckets[$0] ?? [], ix, keepOrder: true)) }
        }
    }

    func applyFilters(_ list: [Conversation], _ ix: ListIndex, keepOrder: Bool = false) -> [Conversation] {
        var out = list
        if unreadOnly { out = out.filter(\.unread) }
        if withTodosOnly { out = out.filter { !ix.openTodos($0.id).isEmpty } }
        if let p = projectFilter { out = out.filter { metas[$0.id]?.projectID == p } }
        if let t = tagFilter { out = out.filter { metas[$0.id]?.tagIDs.contains(t) ?? false } }
        if keepOrder { return out }
        switch mailSort {
        case .newest: return out.sorted { $0.date > $1.date }
        case .oldest: return out.sorted { $0.date < $1.date }
        case .sender: return out.sorted { $0.from.lowercased() < $1.from.lowercased() }
        case .subject: return out.sorted { $0.title.lowercased() < $1.title.lowercased() }
        case .unreadFirst: return out.sorted { ($0.unread ? 0 : 1, $1.date) < ($1.unread ? 0 : 1, $0.date) }
        }
    }

    func dayTitle(_ date: Date?) -> String {
        guard let date else { return "No date" }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return "Today" }
        if cal.isDateInTomorrow(date) { return "Tomorrow" }
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: Date()), to: cal.startOfDay(for: date)).day ?? 0
        if days > 1 && days < 7 { return date.formatted(.dateTime.weekday(.wide)) }
        return date.formatted(.dateTime.month(.abbreviated).day().year())
    }

    func count(_ filter: MailFilter, index: ListIndex? = nil) -> Int {
        mailSections(filter, index: index).reduce(0) { $0 + $1.items.count }
    }
}
