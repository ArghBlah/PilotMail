import SwiftUI

/// Composing, sending, Undo Send, drafts, and recipient suggestions on iOS.
extension PhoneModel {

    func compose(_ draft: PhoneDraft, forwarding: MailMessage? = nil) {
        flushSend()
        composing = ComposeRequest(draft: draft, forwardFrom: forwarding)
    }

    func composeWithFile(_ url: URL) {
        guard url.isFileURL, let from = accounts.first?.email else { return }
        let ok = url.startAccessingSecurityScopedResource()
        defer {
            if ok { url.stopAccessingSecurityScopedResource() }
            if url.path.contains("/Inbox/") { try? FileManager.default.removeItem(at: url) }
        }
        if composing != nil {
            problem = "Finish or cancel the message you're writing, then share \(url.lastPathComponent) again."
            return
        }
        guard let data = try? Data(contentsOf: url) else {
            problem = "Couldn't open \(url.lastPathComponent) to attach it."
            return
        }
        guard data.count <= 18 * 1024 * 1024 else {
            problem = "\(url.lastPathComponent) is too big to email. Gmail takes up to about 18 MB of attachments."
            return
        }
        var d = PhoneDraft(from: from)
        d.subject = url.deletingPathExtension().lastPathComponent
        d.attachments = [MIME.OutgoingAttachment(filename: url.lastPathComponent, data: data)]
        compose(d)
    }

    func composeNew() {
        guard let from = accounts.first?.email else { return }
        compose(PhoneDraft(from: from))
    }

    var undoSendSeconds: Int {
        let d = UserDefaults.standard
        return d.object(forKey: Self.undoSendKey) == nil ? 10 : d.integer(forKey: Self.undoSendKey)
    }

    func send(_ d: PhoneDraft, archiveThread: String? = nil) {
        flushSend()
        let delay = PhoneOutgoing.shared.delaySeconds
        if delay > 0 {
            let sameAccount = d.threadAccount == d.from
            let raw = rawMessage(d)
            let threadID = sameAccount ? d.threadID : nil
            let scheduled = ScheduledSend(
                account: d.from, raw: raw, threadID: threadID,
                sendAt: Date().addingTimeInterval(TimeInterval(delay)),
                subject: d.subject, to: d.to, draft: d, attachments: d.attachments,
                archiveThread: archiveThread
            )
            if let item = try? AnyScheduledSend(scheduled) {
                PhoneOutgoing.shared.queue(item, showUndo: true)
                removeLocalDraftAfterSend(d)
                return
            }
        }
        deliverNow(d, archiveThread: archiveThread)
    }

    func removeLocalDraftAfterSend(_ d: PhoneDraft) {
        if let i = drafts.firstIndex(where: { $0.id == d.id }) {
            let old = drafts.remove(at: i)
            saveDrafts()
            if let sid = old.serverDraftID ?? d.serverDraftID {
                Task { [weak self] in await self?.deleteServerDraft(sid, account: old.from) }
            }
        } else if let sid = d.serverDraftID {
            Task { [weak self] in await self?.deleteServerDraft(sid, account: d.from) }
        }
    }

    func undoSend() {
        sendTask?.cancel()
        sendTask = nil
        guard let d = pendingSend else { return }
        withAnimation { pendingSend = nil }
        composing = ComposeRequest(draft: d)
    }

    func flushSend() {
        sendTask?.cancel()
        sendTask = nil
        if let d = pendingSend {
            withAnimation { pendingSend = nil }
            deliverNow(d, archiveThread: nil)
        }
        PhoneOutgoing.shared.flushOnBackground()
    }

    private func deliverNow(_ d: PhoneDraft, archiveThread: String?) {
        withBackgroundTime("Send") { [weak self] in await self?.deliver(d, archiveThread: archiveThread) }
    }

    private func deliver(_ d: PhoneDraft, archiveThread: String?) async {
        guard let svc = mail(d.from) else {
            keepUnsent(d, because: "\(d.from) isn't on this iPhone any more.")
            return
        }
        let sameAccount = d.threadAccount == d.from
        let raw = rawMessage(d)
        do {
            try await svc.send(raw: raw, threadID: sameAccount ? d.threadID : nil)
            noteSent(d, threadID: sameAccount ? d.threadID : nil)
            if let archiveThread { await archiveAfterSending(archiveThread) }
            if let i = drafts.firstIndex(where: { $0.id == d.id }) {
                let old = drafts.remove(at: i)
                saveDrafts()
                if let sid = old.serverDraftID ?? d.serverDraftID { await deleteServerDraft(sid, account: old.from) }
            } else if let sid = d.serverDraftID {
                await deleteServerDraft(sid, account: d.from)
            }
            try? await Task.sleep(for: .seconds(2), tolerance: .seconds(0.5))
            await refresh()
        } catch {
            keepUnsent(d, because: error.localizedDescription)
        }
    }

    func noteSent(_ d: PhoneDraft, threadID: String?) {
        rememberRecipients(d)
        if d.trackReply {
            let key = threadID.map { "\(d.from)|\($0)" }
            PhoneCalm.shared.trackAfterSending(account: d.from, subject: d.subject, threadKey: key)
        }
        if let t = threadID {
            let key = "\(d.from)|\(t)"
            messageCache[key] = nil
        }
        sentCount += 1
    }

    func archiveAfterSending(_ key: String) async {
        let parts = key.split(separator: "|")
        guard parts.count == 2 else { return }
        let account = String(parts[0])
        let threadID = String(parts[1])
        guard !threadID.isEmpty, let svc = mail(account) else { return }
        hidden.insert(key)
        away.insert(key)
        withAnimation { inbox.removeAll { $0.id == key } }
        saveInbox()
        updateBadge()
        try? await svc.modify(threadID, add: [], remove: ["INBOX"])
    }

    private func keepUnsent(_ d: PhoneDraft, because reason: String) {
        var f = d
        f.failed = reason
        f.savedAt = Date()
        upsertDraft(f)
        let name = d.subject.isEmpty ? "your message" : "“\(d.subject)”"
        problem = "Couldn't send \(name). It's waiting in Drafts at the top of your Inbox: tap it to try again. \(reason)"
    }

    func signatureText(for d: PhoneDraft) -> String? {
        let out = PhoneOutgoing.shared
        let sigID = d.signatureID ?? out.defaultSignatureID(for: d.from)
        if let text = out.signature(sigID)?.text.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            return text
        }
        let legacy = UserDefaults.standard.string(forKey: Self.signatureKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return legacy.isEmpty ? nil : legacy
    }

    func rawMessage(_ d: PhoneDraft) -> String {
        let sameAccount = d.threadAccount == d.from
        let signature = signatureText(for: d)
        return MIME.build(from: d.from, to: d.to, cc: d.cc, bcc: d.bcc, subject: d.subject,
                          body: d.finalBody(signature: signature), html: d.finalHTML(signature: signature),
                          inReplyTo: sameAccount ? d.inReplyTo : nil, references: sameAccount ? d.references : nil,
                          attachments: d.attachments)
    }

    // MARK: Drafts

    func saveDraft(_ d: PhoneDraft) {
        var d = d
        d.savedAt = Date()
        d.failed = nil
        upsertDraft(d)
        guard let svc = mail(d.from) else { return }
        let raw = rawMessage(d)
        let threadID = d.threadAccount == d.from ? d.threadID : nil
        let existing = d.serverDraftID
        let id = d.id
        Task { [weak self] in
            do {
                let remote: RemoteDraft
                if let existing { remote = try await Self.updateServerDraft(svc, existing, raw: raw, threadID: threadID) }
                else { remote = try await Self.createServerDraft(svc, raw: raw, threadID: threadID) }
                guard let self, let i = self.drafts.firstIndex(where: { $0.id == id }) else { return }
                self.drafts[i].serverDraftID = remote.id
                self.saveDrafts()
            } catch {
                // Safe on this iPhone; server sync will retry on next save.
            }
        }
    }

    func deleteDraft(_ d: PhoneDraft) {
        let sid = drafts.first(where: { $0.id == d.id })?.serverDraftID ?? d.serverDraftID
        withAnimation { drafts.removeAll { $0.id == d.id } }
        saveDrafts()
        if let sid { Task { [weak self] in await self?.deleteServerDraft(sid, account: d.from) } }
    }

    private func upsertDraft(_ d: PhoneDraft) {
        var d = d
        if let i = drafts.firstIndex(where: { $0.id == d.id }) {
            if d.serverDraftID == nil { d.serverDraftID = drafts[i].serverDraftID }
            drafts.remove(at: i)
        }
        withAnimation { drafts.insert(d, at: 0) }
        saveDrafts()
    }

    private func deleteServerDraft(_ id: String, account: String) async {
        guard let svc = mail(account) else { return }
        if let g = svc as? GmailAPI { try? await g.deleteDraft(id) }
        else if let i = svc as? IMAPService { try? await i.deleteDraft(id) }
    }

    private static func createServerDraft(_ svc: MailService, raw: String, threadID: String?) async throws -> RemoteDraft {
        if let g = svc as? GmailAPI { return try await g.createDraft(raw: raw, threadID: threadID) }
        if let i = svc as? IMAPService { return try await i.createDraft(raw: raw, threadID: threadID) }
        throw MailError.server("This account can't keep drafts.")
    }

    private static func updateServerDraft(_ svc: MailService, _ id: String, raw: String, threadID: String?) async throws -> RemoteDraft {
        if let g = svc as? GmailAPI { return try await g.updateDraft(id, raw: raw, threadID: threadID) }
        if let i = svc as? IMAPService { return try await i.updateDraft(id, raw: raw, threadID: threadID) }
        throw MailError.server("This account can't keep drafts.")
    }

    // MARK: Recipient suggestions

    func rememberRecipients(_ d: PhoneDraft) {
        let sent = PhoneDraft.splitAddresses([d.to, d.cc, d.bcc].joined(separator: ","))
        guard !sent.isEmpty else { return }
        let addresses = Set(sent.map { MIME.address($0).lowercased() })
        recentRecipients = sent + recentRecipients.filter { !addresses.contains(MIME.address($0).lowercased()) }
        if recentRecipients.count > 200 { recentRecipients = Array(recentRecipients.prefix(200)) }
        UserDefaults.standard.set(recentRecipients, forKey: "phoneRecipients")
    }

    func suggestions(for typed: String, excluding already: String) -> [String] {
        let q = typed.trimmingCharacters(in: .whitespaces).lowercased()
        guard q.count >= 2 else { return [] }
        let mine = Set(accounts.map { $0.email.lowercased() })
        var skip = Set(PhoneDraft.splitAddresses(already).map { MIME.address($0).lowercased() }).union(mine)
        var pool = recentRecipients
        for t in inbox where !t.lastFromMe && !t.fromAddress.isEmpty {
            let name = t.from.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if name.isEmpty || name.contains("@") { pool.append(t.fromAddress) }
            else if name.contains(",") { pool.append("\"\(name)\" <\(t.fromAddress)>") }
            else { pool.append("\(name) <\(t.fromAddress)>") }
        }
        var out: [String] = []
        for p in pool {
            let a = MIME.address(p).lowercased()
            guard !skip.contains(a), p.lowercased().contains(q) else { continue }
            skip.insert(a)
            out.append(p)
            if out.count == 4 { break }
        }
        return out
    }
}
