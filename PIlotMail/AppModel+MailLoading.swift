import Foundation

/// Mail loading, folders, pagination, launch snapshots, message caching, prefetching, and attachments.
extension AppModel {

    // MARK: - Loading from mail servers

    /// Loads everything, most-used first:
    /// 1. Inboxes and calendars, every account at the same time. Each inbox shows the moment it arrives.
    /// 2. The Reminder and Set Aside lists (Upcoming, Set Aside and Today).
    /// 3. A little later, in the background: folders, Sent, routine spotting, then downloading the newest emails.
    /// An account that can't be reached keeps showing what it had, instead of going blank.
    /// `quiet`: an automatic refresh (the mail-check panel only shows if something goes wrong).
    func refresh(quiet: Bool = false) async {
        if isLoading {
            guard !refreshQueued else { await waitWhile { self.isLoading }; return }
            refreshQueued = true
            await waitWhile { self.isLoading }
            refreshQueued = false
            guard !isLoading else { return }
        }
        isLoading = true
        defer { isLoading = false }
        while isCheckingMail { try? await Task.sleep(for: .milliseconds(200), tolerance: .milliseconds(50)) }
        let span = PilotPerf.begin("Refresh everything"); defer { PilotPerf.end(span) }
        let first = lastChecked == nil
        await wakeReminders()

        let range = calendar.eventRange
        async let calendarProblems = calendar.loadCalendars(accounts: accounts, clients: clients, from: range.from, to: range.to)
        let before = Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" })
        var problems = await loadInboxes(quiet: quiet)
        await SenderRules.shared.rescueAllowed(self)
        Task { await SpamFilter.shared.keepLearning(self) }
        Task { await SenderRules.shared.syncFilters(self) }
        CalmMail.shared.mailArrived(self, before: first ? [] : before)
        if !first { BackgroundMode.shared.newMail(self, before: before) }
        if !first { await SignInCodes.shared.scan(self, before: before) }
        problems += await loadSavedLists()
        problems += await calendarProblems

        lastChecked = Date()
        errorMessage = problems.isEmpty ? nil : problems.joined(separator: "\n")
        if !searchText.isEmpty { await runSearch() }
        if let f = currentFolder { await openFolder(f) }
        saveLaunchSnapshot()
        DraftStore.shared.model = self
        Task { await DraftStore.shared.pullFromServers() }
        Task { await backgroundRefresh(first: first) }
    }

    /// Quick check for new mail: just the inboxes (and the open folder). Used by the Check Mail button.
    func checkMail(quiet: Bool = false) async {
        if isCheckingMail || isLoading {
            guard !quiet else { return }
            guard !checkQueued else { await waitWhile { self.isCheckingMail || self.isLoading }; return }
            checkQueued = true
            await waitWhile { self.isCheckingMail || self.isLoading }
            checkQueued = false
            guard !isCheckingMail && !isLoading else { return }
        }
        isCheckingMail = true
        defer { isCheckingMail = false }
        let span = PilotPerf.begin("Check mail"); defer { PilotPerf.end(span) }
        await wakeReminders()
        let before = Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" })
        let problems = await loadInboxes(quiet: quiet)
        await SenderRules.shared.rescueAllowed(self)
        Task { await SpamFilter.shared.keepLearning(self) }
        CalmMail.shared.mailArrived(self, before: before)
        BackgroundMode.shared.newMail(self, before: before)
        await SignInCodes.shared.scan(self, before: before)
        lastChecked = Date()
        DraftStore.shared.model = self
        await DraftStore.shared.retryOrphans()
        Task { await DraftStore.shared.pullFromServers() }
        if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
        if Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" }) != before {
            saveLaunchSnapshot()
            Task { await prefetchMessages() }
        }
        if let f = currentFolder { await openFolder(f) }
    }

    /// Between the regular checks, every 30 seconds: just the Gmail inboxes (iCloud already says the moment
    /// mail arrives), so sign-in codes and new mail turn up quickly. Settings → Capture → Keep it ready.
    func quickGmailCheck() async {
        guard SignInCodes.fastGmail, !isCheckingMail && !isLoading else { return }
        let gmail = accounts.filter { $0.imap == nil }
        guard !gmail.isEmpty else { return }
        isCheckingMail = true
        defer { isCheckingMail = false }
        struct Mark: Sendable { let email: String; let mark: String? }
        let apis: [(String, GmailAPI)] = gmail.compactMap { a in (mail(a.email) as? GmailAPI).map { (a.email, $0) } }
        let answers: [Mark] = await allAtOnce(apis) { job in
            let mark = try? await job.1.profile().historyId
            return Mark(email: job.0, mark: mark)
        }
        var marks: [String: String] = [:]
        for a in answers { if let m = a.mark { marks[a.email] = m } }
        let changed = gmail.filter { a in
            guard let mark = marks[a.email] else { return false }
            return gmailMarks[a.email] != mark
        }
        guard !changed.isEmpty else { return }
        let before = Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" })
        let problems = await loadInboxes(quiet: true, only: changed)
        for a in changed where !problems.contains(where: { $0.contains(a.email) }) { gmailMarks[a.email] = marks[a.email] }
        guard Set(inboxThreads.map { "\($0.id)#\($0.messageCount)" }) != before else { return }
        CalmMail.shared.mailArrived(self, before: before)
        BackgroundMode.shared.newMail(self, before: before)
        await SignInCodes.shared.scan(self, before: before)
        saveLaunchSnapshot()
        Task { await prefetchMessages() }
    }

    /// Waits (a fifth of a second at a time, two minutes at most) while `busy` says so.
    func waitWhile(_ busy: () -> Bool) async {
        var waited = 0
        while busy() && waited < 600 {
            try? await Task.sleep(for: .milliseconds(200), tolerance: .milliseconds(50))
            waited += 1
        }
    }

    /// Every account's inbox at once. Returns any problems.
    func loadInboxes(quiet: Bool = false, only: [Account]? = nil) async -> [String] {
        let list = only ?? accounts
        let emails = list.map(\.email)
        MailCheckProgress.shared.begin(list, quiet: quiet)
        let problems = await withTaskGroup(of: String?.self) { group in
            for e in emails { group.addTask { await self.loadInbox(e) } }
            var problems: [String] = []
            for await p in group { if let p { problems.append(p) } }
            return problems
        }
        MailCheckProgress.shared.finishAccounts()
        return problems
    }

    /// One account's inbox, shown as soon as it arrives (the other accounts don't hold it up).
    func loadInbox(_ email: String) async -> String? {
        guard let svc = mail(email) else { MailCheckProgress.shared.skip(email); return nil }
        MailCheckProgress.shared.checking(email)
        do {
            let loaded = try await svc.threads(labelID: "INBOX", query: nil, max: inboxLimit)
            guard account(email) != nil else { MailCheckProgress.shared.skip(email); return nil }
            if loaded.count >= inboxLimit { inboxFull.insert(email) } else { inboxFull.remove(email) }
            let fresh = VisualRuleBuilderStore.shared.screen(
                Screener.shared.screen(
                    MuteStore.shared.screen(SenderRules.shared.screen(loaded, model: self), model: self), model: self),
                model: self
            )
            .filter { !SnoozeManager.shared.isSnoozed($0.id, groupKey: groupKey(for: $0.id)) }
            SpamFilter.shared.review(fresh)
            let old = Dictionary(inboxThreads.filter { $0.account == email }.map { ($0.id, $0.messageCount) },
                                 uniquingKeysWith: { a, _ in a })
            for t in fresh where old[t.id].map({ $0 != t.messageCount }) ?? false { messageCache[t.id] = nil }
            let changed = fresh.filter { old[$0.id] != $0.messageCount }.count
            inboxThreads = inboxThreads.filter { $0.account != email } + fresh
            SelfNotes.shared.process(fresh, model: self)
            CalmMail.shared.updateDelivery(self, notify: false)
            MailCheckProgress.shared.done(email, new: changed, total: fresh.count)
            return nil
        } catch {
            MailCheckProgress.shared.failed(email, error)
            return "\(email) mail: \(error.localizedDescription)"
        }
    }

    /// The Reminder (Upcoming) and Set Aside lists, every account at once.
    func loadSavedLists() async -> [String] {
        let emails = accounts.map(\.email)
        return await withTaskGroup(of: String?.self) { group in
            for e in emails { group.addTask { await self.loadSavedLists(e) } }
            var problems: [String] = []
            for await p in group { if let p { problems.append(p) } }
            return problems
        }
    }

    func loadSavedLists(_ email: String) async -> String? {
        guard let svc = mail(email) else { return nil }
        do {
            let reminderID = try await systemLabel(Config.reminderLabelName, for: email)
            let asideID = try await systemLabel(Config.setAsideLabelName, for: email)
            async let r = svc.threads(labelID: reminderID, query: nil, max: 100)
            async let s = svc.threads(labelID: asideID, query: nil, max: 100)
            let (waiting, aside) = try await (r, s)
            guard account(email) != nil else { return nil }
            reminderThreads = reminderThreads.filter { $0.account != email } + waiting
            setAsideThreads = setAsideThreads.filter { $0.account != email } + aside
            return nil
        } catch {
            return "\(email) lists: \(error.localizedDescription)"
        }
    }

    /// The less-used parts, after mail and calendars are on screen.
    func backgroundRefresh(first: Bool) async {
        if first { try? await Task.sleep(for: .seconds(2), tolerance: .seconds(0.5)) }
        let stale = foldersLoadedAt.map { Date().timeIntervalSince($0) > 3600 } ?? true
        let emails = accounts.map(\.email).filter { stale || labels[$0] == nil }
        if stale { foldersLoadedAt = Date() }
        await withTaskGroup(of: Void.self) { group in
            for e in emails { group.addTask { await self.loadFolders(e) } }
        }
        await withTaskGroup(of: Void.self) { group in
            for e in accounts.map(\.email) { group.addTask { await self.loadSent(e) } }
        }
        CalmMail.shared.checkWaiting(self)
        if first { try? await Task.sleep(for: .seconds(3), tolerance: .seconds(0.5)) }
        await RoutineStore.shared.loadAllRules(model: self)
        await RoutineStore.shared.detect(model: self)
        if first { try? await Task.sleep(for: .seconds(3), tolerance: .seconds(0.5)) }
        await prefetchMessages()
        saveLaunchSnapshot()
    }

    func loadSent(_ email: String) async {
        guard let svc = mail(email), let list = try? await svc.threads(labelID: "SENT", query: nil, max: 30),
              account(email) != nil else { return }
        sentThreads = sentThreads.filter { $0.account != email } + list
    }

    // MARK: - Launch snapshot

    /// Shows what was on screen last time, before anything has loaded.
    func showLaunchSnapshot() {
        guard let s = LaunchCache.load() else { return }
        let known = Set(accounts.map(\.email))
        inboxThreads = s.inbox.filter { known.contains($0.account) }
        reminderThreads = s.reminders.filter { known.contains($0.account) }
        setAsideThreads = s.aside.filter { known.contains($0.account) }
        sentThreads = s.sent.filter { known.contains($0.account) }
        events = s.events.filter { known.contains($0.account) || (useAppleCalendar && $0.account == AppleCalendar.accountKey) }
            .sorted { $0.start < $1.start }
        SummaryCache.shared.seed(s.summaries.filter { known.contains($0.account) })
        CalmMail.shared.updateDelivery(self, notify: false)
    }

    /// Saves the lists for next launch (in the background; when quitting, right away).
    func saveLaunchSnapshot(waitUntilWritten: Bool = false) {
        guard !accounts.isEmpty else { return }
        let lists = inboxThreads + reminderThreads + setAsideThreads + sentThreads
        let s = LaunchSnapshot(inbox: inboxThreads, reminders: reminderThreads, aside: setAsideThreads,
                               sent: sentThreads, events: events,
                               summaries: SummaryCache.shared.entries(for: Set(lists.map(\.id))))
        LaunchCache.save(s, waitUntilWritten: waitUntilWritten)
    }

    // MARK: - Folders & pagination

    func loadFolders(_ email: String) async {
        if folders[email] == nil { folders[email] = defaultFolders(email) }
        guard let svc = mail(email) else { folderErrors[email] = "Not signed in"; return }
        do {
            folders[email] = try await svc.folders()
            labels[email] = try await svc.labels()
                .filter { $0.isUserLabel && !$0.name.hasPrefix("Pilot/") }
                .sorted { $0.name.lowercased() < $1.name.lowercased() }
            folderErrors[email] = nil
        } catch {
            folderErrors[email] = error.localizedDescription
            ProblemLog.shared.note("Folders", "\(email): \(error.localizedDescription)")
        }
    }

    func defaultFolders(_ email: String) -> [MailFolder] {
        if account(email)?.isIMAP == true {
            return [MailFolder(account: email, labelID: "INBOX", name: "Inbox", path: "Inbox", depth: 0, icon: "tray")]
        }
        return MailFolder.system(for: email)
    }

    func openFolder(_ folder: MailFolder) async {
        let span = PilotPerf.begin("Open folder"); defer { PilotPerf.end(span) }
        if currentFolder?.id != folder.id { folderThreads = []; folderLimit = 100; folderFull = false }
        currentFolder = folder
        searchResults = nil
        if folder.isUnified {
            isLoadingFolder = folderThreads.isEmpty
            defer { isLoadingFolder = false }
            var all: [MailThread] = []
            var problems: [String] = []
            var full = false
            let each = folderLimit * 60 / 100
            for a in includedAccounts {
                guard let svc = mail(a.email) else { continue }
                do {
                    let got = try await svc.threads(labelID: folder.labelID, query: nil, max: each)
                    if got.count >= each { full = true }
                    all += got
                }
                catch { problems.append("\(a.email): \(error.localizedDescription)") }
            }
            if currentFolder?.id == folder.id { folderThreads = all.sorted { $0.date > $1.date }; folderFull = full }
            if !problems.isEmpty { errorMessage = "\(folder.name): " + problems.joined(separator: "\n") }
            return
        }
        guard let svc = mail(folder.account) else { return }
        isLoadingFolder = folderThreads.isEmpty
        defer { isLoadingFolder = false }
        do {
            let threads = try await svc.threads(labelID: folder.labelID, query: nil, max: folderLimit)
            if currentFolder?.id == folder.id { folderThreads = threads; folderFull = threads.count >= folderLimit }
        } catch { errorMessage = "\(folder.path): \(error.localizedDescription)" }
    }

    var canLoadMore: Bool {
        guard searchResults == nil else { return false }
        if currentFolder != nil { return folderFull && folderLimit < AppModel.maxListSize }
        return mailFilter == .inbox && !inboxFull.isEmpty && inboxLimit < AppModel.maxListSize
    }

    func loadMore() async {
        guard canLoadMore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        if let f = currentFolder {
            folderLimit = min(folderLimit + 100, AppModel.maxListSize)
            await openFolder(f)
        } else {
            inboxLimit = min(inboxLimit + 100, AppModel.maxListSize)
            let problems = await loadInboxes()
            if !problems.isEmpty { errorMessage = problems.joined(separator: "\n") }
        }
    }

    func closeFolder() {
        currentFolder = nil
        folderThreads = []
    }

    func systemLabel(_ name: String, for email: String) async throws -> String {
        if let id = systemLabels[email]?[name] { return id }
        guard let svc = mail(email) else { throw APIError.notSignedIn(email) }
        let id = try await svc.labelID(named: name)
        systemLabels[email, default: [:]][name] = id
        return id
    }

    // MARK: - Opening conversations, caching & attachments

    func loadMessages(_ conversation: Conversation) async -> [MailMessage] {
        var all: [MailMessage] = []
        let expected = Dictionary(conversation.threads.map { ($0.id, $0.messageCount) }, uniquingKeysWith: { a, _ in a })
        for key in memberKeys(conversation.id) {
            if let msgs = cachedMessages(key, expectedCount: expected[key]) { all += msgs; continue }
            if let msgs = await downloadMessages(key) { all += msgs }
        }
        return all.sorted { $0.date < $1.date }
    }

    func markReadAfterViewing(_ conversation: Conversation) async {
        keepUnread.remove(conversation.id)
        let unread = conversation.threads.filter(\.unread)
        guard !unread.isEmpty else { return }
        try? await Task.sleep(for: .seconds(5), tolerance: .seconds(1))
        guard !Task.isCancelled, !keepUnread.contains(conversation.id) else { return }
        setUnreadLocally(conversation, unread: false)
        for t in unread {
            try? await mail(t.account)?.modify(t.threadID, add: [], remove: ["UNREAD"])
            updateCachedMessages(t.id) { $0.unread = false }
        }
    }

    func setMessageUnread(_ message: MailMessage, in conversation: Conversation, unread: Bool) async {
        let key = "\(message.account)|\(message.threadID)"
        updateCachedMessages(key) { if $0.id == message.id { $0.unread = unread } }
        if unread {
            keepUnread.insert(conversation.id)
            setUnreadLocally(conversation, unread: true)
        } else if !(messageCache[key]?.contains(where: \.unread) ?? false) {
            setUnreadLocally(conversation, unread: false)
        }
        do { try await mail(message.account)?.setMessageUnread(message, unread) }
        catch { errorMessage = "Couldn't change read status: \(error.localizedDescription)" }
    }

    func updateCachedMessages(_ key: String, _ change: (inout MailMessage) -> Void) {
        guard var msgs = messageCache[key] ?? MessageCache.load(key) else { return }
        for i in msgs.indices { change(&msgs[i]) }
        messageCache[key] = msgs
        used(key)
        MessageCache.save(key, msgs)
    }

    func cachedMessages(_ key: String, expectedCount: Int?) -> [MailMessage]? {
        if let mem = messageCache[key], expectedCount == nil || mem.count == expectedCount { used(key); return mem }
        if let disk = MessageCache.load(key), !disk.isEmpty, expectedCount == nil || disk.count == expectedCount {
            messageCache[key] = disk
            used(key)
            return disk
        }
        return nil
    }

    func used(_ key: String) {
        if let i = cacheOrder.lastIndex(of: key) { cacheOrder.remove(at: i) }
        cacheOrder.append(key)
        guard cacheOrder.count > cacheLimit else { return }
        let drop = cacheOrder.prefix(cacheOrder.count - cacheLimit)
        cacheOrder.removeFirst(drop.count)
        for k in drop { messageCache[k] = nil }
    }

    func downloadMessagesFor(key: String) async -> [MailMessage]? { await downloadMessages(key) }

    @discardableResult
    func downloadMessages(_ key: String, keepInMemory: Bool = true) async -> [MailMessage]? {
        guard let svc = mail(forKey: key) else { return nil }
        let threadID = String(key.split(separator: "|").last ?? "")
        do {
            let msgs = try await svc.messages(threadID: threadID)
            if keepInMemory || messageCache[key] != nil { messageCache[key] = msgs; used(key) }
            MessageCache.save(key, msgs)
            return msgs
        } catch {
            if keepInMemory { errorMessage = error.localizedDescription }
            return nil
        }
    }

    func prefetchMessages() async {
        guard !isPrefetching else { return }
        isPrefetching = true
        defer { isPrefetching = false }
        let newest = inboxThreads.sorted { $0.date > $1.date }.prefix(30)
        var need: [String] = []
        for t in newest {
            if messageCache[t.id]?.count == t.messageCount { continue }
            let key = t.id
            let saved = await Task.detached(priority: .utility) { MessageCache.load(key)?.count }.value
            if saved == t.messageCount { continue }
            need.append(t.id)
        }
        guard !need.isEmpty else { return }
        let progress = MailCheckProgress.shared
        progress.downloading(done: 0, of: need.count)
        for (i, id) in need.enumerated() {
            await downloadMessages(id, keepInMemory: false)
            progress.downloading(done: i + 1, of: need.count)
            try? await Task.sleep(for: .milliseconds(150), tolerance: .milliseconds(50))
        }
    }

    func setUnreadLocally(_ conversation: Conversation, unread: Bool) {
        let ids = Set(conversation.threads.map(\.id))
        func fix(_ list: inout [MailThread]) {
            for i in list.indices where ids.contains(list[i].id) && list[i].unread != unread {
                list[i].unread = unread
            }
        }
        fix(&inboxThreads); fix(&reminderThreads); fix(&setAsideThreads); fix(&folderThreads); fix(&sentThreads)
        if var r = searchResults { fix(&r); searchResults = r }
    }

    func loadInlineImages(_ message: MailMessage) async -> [String: Data] {
        let key = "\(message.account)|\(message.id)"
        if let hit = inlineImages[key] { return hit }
        var out: [String: Data] = [:]
        if let saved = await InlineImageStore.shared.load(key), Set(saved.keys) == Set(message.inline.keys) {
            out = saved
        } else {
            guard let svc = mail(message.account) else { return [:] }
            for (cid, info) in message.inline {
                if let d = try? await svc.attachment(messageID: info.messageID, attachmentID: info.attachmentID) {
                    out[cid] = d
                }
            }
            guard out.count == message.inline.count else { return out }
            InlineImageStore.shared.save(out, for: key)
        }
        inlineImages[key] = out
        inlineOrder.append(key)
        var bytes = inlineImages.values.reduce(0) { $0 + $1.values.reduce(0) { $0 + $1.count } }
        while bytes > 40_000_000 || inlineOrder.count > 60, inlineOrder.count > 1 {
            let old = inlineOrder.removeFirst()
            bytes -= inlineImages[old]?.values.reduce(0) { $0 + $1.count } ?? 0
            inlineImages[old] = nil
        }
        return out
    }

    func downloadAttachment(_ a: AttachmentInfo, account: String) async -> Data? {
        guard let svc = mail(account) else { return nil }
        do { return try await svc.attachment(messageID: a.messageID, attachmentID: a.attachmentID) }
        catch { errorMessage = error.localizedDescription; return nil }
    }

    func outgoingAttachments(of m: MailMessage) async -> [MIME.OutgoingAttachment] {
        var out: [MIME.OutgoingAttachment] = []
        for a in m.attachments {
            if let data = await downloadAttachment(a, account: m.account) { out.append(.init(filename: a.filename, data: data)) }
        }
        return out
    }
}
