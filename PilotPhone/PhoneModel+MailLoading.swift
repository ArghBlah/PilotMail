import SwiftUI

/// Mail loading, secondary lists, folders, search, calendar events, reading, and attachments on iOS.
extension PhoneModel {

    // MARK: Checking for mail

    /// Every Inbox at once. If a check is already running, one more follows it (so a new account is included).
    func refresh() async {
        if isLoading { rerun = true; return }
        isLoading = true
        repeat {
            rerun = false
            await loadInboxes()
        } while rerun
        isLoading = false
    }

    func loadInboxes() async {
        var jobs: [(String, MailService)] = []
        for a in accounts { if let s = mail(a.email) { jobs.append((a.email, s)) } }
        guard !jobs.isEmpty else { inbox = []; return }

        let results: [AccountAnswer<[MailThread]>] = await allAtOnce(jobs) { job in
            let (email, svc) = job
            let result: Result<[MailThread], Error>
            do { result = .success(try await svc.threads(labelID: "INBOX", query: nil, max: 50)) } catch { result = .failure(error) }
            return AccountAnswer(email: email, result: result)
        }

        var fresh: [MailThread] = []
        var seen: Set<String> = []
        for answer in results {
            let email = answer.email, result = answer.result
            switch result {
            case .success(let threads):
                accountProblems[email] = nil
                fresh += threads
                seen.formUnion(threads.map(\.id))
            case .failure(let error):
                accountProblems[email] = error.localizedDescription
                fresh += inbox.filter { $0.account == email }
            }
        }
        hidden = hidden.filter { seen.contains($0) }
        let pendingID = pending?.thread.id
        let snoozedIDs = PhoneSnooze.shared.snoozedIDs
        let filtered = fresh
            .filter { !hidden.contains($0.id) && !snoozedIDs.contains($0.id) && $0.id != pendingID }
            .sorted { $0.date > $1.date }
        let collapsed = MailDedupe.collapse(filtered)
        twinsOf = collapsed.twins
        withAnimation {
            inbox = collapsed.kept
        }
        PhoneNotes.shared.process(collapsed.kept, model: self)
        lastChecked = Date()
        saveInbox()
        updateBadge()
        PhoneSpamFilter.shared.review(inbox, sentTo: sentToAddresses)
        PhoneCalm.shared.checkWaiting(inbox: inbox, setAside: setAsideThreads, sent: sentThreads)
        PhoneQuietTimesStatus.shared.refresh(self)
        Task { [weak self] in
            guard let self else { return }
            await self.loadSecondaryLists()
            await PhoneSpamFilter.shared.keepLearning(self)
        }
    }

    /// Loads Set Aside and recent Sent conversations in the background (for Set Aside, Waiting On, and SpamFilter).
    func loadSecondaryLists() async {
        var jobs: [(String, MailService)] = []
        for a in accounts { if let s = mail(a.email) { jobs.append((a.email, s)) } }
        guard !jobs.isEmpty else { return }

        struct Secondary: Sendable { let setAside: [MailThread]; let sent: [MailThread] }
        let answers: [AccountAnswer<Secondary>] = await allAtOnce(jobs) { job in
            let (email, svc) = job
            let asideLabel = try? await svc.labelID(named: Config.setAsideLabelName)
            let aside = asideLabel != nil ? ((try? await svc.threads(labelID: asideLabel, query: nil, max: 50)) ?? []) : []
            let sent = (try? await svc.threads(labelID: "SENT", query: nil, max: 30)) ?? []
            return AccountAnswer(email: email, result: .success(Secondary(setAside: aside, sent: sent)))
        }
        var allAside: [MailThread] = []
        var allSent: [MailThread] = []
        for a in answers {
            if case .success(let sec) = a.result {
                allAside += sec.setAside
                allSent += sec.sent
            }
        }
        setAsideThreads = allAside.filter { !away.contains($0.id) }.sorted { $0.date > $1.date }
        sentThreads = allSent.sorted { $0.date > $1.date }
        PhoneCalm.shared.checkWaiting(inbox: inbox, setAside: setAsideThreads, sent: sentThreads)
    }

    // MARK: Calm Mail helpers

    var sentToAddresses: Set<String> {
        Set(recentRecipients.map { MIME.address($0).lowercased() })
    }

    var calmInbox: [MailThread] {
        PhoneCalm.shared.inbox(inbox, sentTo: sentToAddresses, myAccounts: Set(accounts.map(\.email)))
    }

    var noteThreads: [MailThread] {
        PhoneCalm.shared.notes(inbox, myAccounts: Set(accounts.map(\.email)))
    }

    // MARK: Folders and search

    func loadFolders(force: Bool = false) async {
        for a in accounts where force || folders[a.email] == nil {
            guard let svc = mail(a.email) else { continue }
            do {
                let list = try await svc.folders()
                folders[a.email] = list.filter { $0.labelID != "IMPORTANT" }
                folderProblems[a.email] = nil
            } catch {
                folderProblems[a.email] = error.localizedDescription
            }
        }
    }

    func threads(in f: MailFolder, max: Int) async throws -> [MailThread] {
        guard let svc = mail(f.account) else { throw APIError.notSignedIn(f.account) }
        return try await svc.threads(labelID: f.labelID, query: nil, max: max)
    }

    func searchAll(_ text: String) async -> (found: [MailThread], problems: [String]) {
        let q = text.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return ([], []) }
        let expr = SearchExpr.parse(q) ?? .word(q)
        var jobs: [(String, MailService)] = []
        for a in accounts { if let s = mail(a.email) { jobs.append((a.email, s)) } }
        let results: [AccountAnswer<[MailThread]>] = await allAtOnce(jobs) { job in
            let (email, svc) = job
            let result: Result<[MailThread], Error>
            do { result = .success(try await svc.search(expr, max: 40)) } catch { result = .failure(error) }
            return AccountAnswer(email: email, result: result)
        }
        var found: [MailThread] = [], problems: [String] = []
        for answer in results {
            let email = answer.email, r = answer.result
            switch r {
            case .success(let list): found += list
            case .failure(let e): problems.append("\(email): \(e.localizedDescription)")
            }
        }
        return (found.sorted { $0.date > $1.date }, problems)
    }

    func setUnread(_ t: MailThread, _ unread: Bool) {
        if let i = inbox.firstIndex(where: { $0.id == t.id }) { inbox[i].unread = unread }
        saveInbox()
        updateBadge()
        guard let svc = mail(t.account) else { return }
        Task { [weak self] in
            do {
                if unread { try await svc.modify(t.threadID, add: ["UNREAD"], remove: []) }
                else { try await svc.modify(t.threadID, add: [], remove: ["UNREAD"]) }
            } catch {
                self?.problem = "Couldn't mark “\(t.subject)” as \(unread ? "unread" : "read"). \(error.localizedDescription)"
            }
        }
    }

    // MARK: Calendar

    func loadEvents() async {
        let cal = Calendar.current
        let start = cal.startOfDay(for: Date())
        guard let end = cal.date(byAdding: .day, value: 2, to: start) else { return }
        var found: [CalEvent] = []
        var failed: [String] = []
        for a in accounts where !a.isIMAP {
            guard let client = clients[a.email] else { continue }
            let api = CalendarAPI(client: client)
            do {
                for list in try await api.calendars() where list.selected ?? true {
                    found += (try? await api.events(in: list, from: start, to: end)) ?? []
                }
            } catch {
                failed.append(a.email)
            }
        }
        found += PhoneAppleCalendar.shared.events(from: start, to: end)
        var seen: Set<String> = []
        events = found.sorted { $0.start < $1.start }.filter { e in
            seen.insert("\(e.title.lowercased())|\(e.start.timeIntervalSince1970)|\(e.allDay)").inserted
        }
        calendarProblem = failed.isEmpty ? nil : "Couldn't check the calendar for \(failed.joined(separator: ", "))."
        eventsLoaded = Date()
    }

    // MARK: Reading & Attachments

    func messages(_ t: MailThread) async throws -> [MailMessage] {
        guard let svc = mail(t.account) else { throw APIError.notSignedIn(t.account) }
        return try await svc.messages(threadID: t.threadID)
    }

    func inlineImages(_ m: MailMessage) async -> [String: Data] {
        guard !m.inline.isEmpty, let svc = mail(m.account) else { return [:] }
        var out: [String: Data] = [:]
        for (cid, info) in m.inline {
            if let data = try? await svc.attachment(messageID: info.messageID, attachmentID: info.attachmentID) { out[cid] = data }
        }
        return out
    }

    func attachmentData(_ a: AttachmentInfo, account: String) async -> Data? {
        guard let svc = mail(account) else { return nil }
        return try? await svc.attachment(messageID: a.messageID, attachmentID: a.attachmentID)
    }

    func download(_ a: AttachmentInfo, account: String) async -> URL? {
        guard let data = await attachmentData(a, account: account) else {
            problem = "Couldn't download \(a.filename)."
            return nil
        }
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("Attachments/\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let name = a.filename.isEmpty ? "Attachment" : a.filename.replacingOccurrences(of: "/", with: "-")
            let url = dir.appendingPathComponent(name)
            try data.write(to: url)
            return url
        } catch {
            problem = "Couldn't download \(a.filename). \(error.localizedDescription)"
            return nil
        }
    }
}
