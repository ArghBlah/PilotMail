import Foundation

/// A Gmail conversation as shown in the list (summary only; full messages load when opened).
struct MailThread: Identifiable, Hashable, Sendable, Codable {
    var id: String { "\(account)|\(threadID)" }
    let account: String
    let threadID: String
    let subject: String
    let from: String            // latest sender's name
    let participants: [String]
    let snippet: String
    let date: Date              // latest message
    var unread: Bool
    let messageCount: Int
    let labelIDs: Set<String>
    // For calm email (CalmMail.swift):
    var fromAddress: String = ""         // latest sender who isn't you, lowercased
    var unsubscribe: String = ""         // their List-Unsubscribe header, if any
    var oneClickUnsubscribe = false      // they support one-click unsubscribe
    var lastFromMe = false               // the newest message is one you sent
    var historyID = ""                   // Gmail's change marker: a new one means the conversation changed
    // (9.3) For spotting the same email in several of your accounts, and notes to yourself.
    // Optional so older saved lists still load.
    var messageID: String? = nil         // RFC Message-ID of the newest message (cleaned, lowercased)
    var senderAddress: String? = nil     // From of the newest message, even when it's you
    var recipients: [String]? = nil      // To + Cc of the newest message, lowercased addresses

    var webURL: URL {
        // Static URL pattern for Gmail web interface; force-unwrap is safe but made explicit.
        guard let url = URL(string: "https://mail.google.com/mail/?authuser=\(account)#all/\(threadID)") else {
            fatalError("Invalid Gmail web URL for account \(account), thread \(threadID)")
        }
        return url
    }
}

struct GLabel: Decodable, Hashable, Sendable {
    let id: String
    let name: String
    let type: String?
    var isUserLabel: Bool { type == "user" }
}

/// A mailbox to browse: one of Gmail's built-in folders, or one of your labels (Gmail's version of IMAP folders).
struct MailFolder: Hashable, Identifiable, Sendable {
    var id: String { "\(account)|\(labelID ?? "ALL")" }
    let account: String
    let labelID: String?   // nil = All Mail
    let name: String       // last part of the path, e.g. "Receipts"
    let path: String       // full path, e.g. "Finances/Receipts"
    let depth: Int
    let icon: String

    /// Gmail's built-in folders, in the order Gmail shows them.
    static func system(for account: String) -> [MailFolder] {
        [("INBOX", "Inbox", "tray"), ("STARRED", "Starred", "star"), ("IMPORTANT", "Important", "tag"),
         ("SENT", "Sent", "paperplane"), ("DRAFT", "Drafts", "doc"), (nil, "All Mail", "archivebox"),
         ("SPAM", "Spam", "xmark.octagon"), ("TRASH", "Trash", "trash")]
            .map { MailFolder(account: account, labelID: $0.0, name: $0.1, path: $0.1, depth: 0, icon: $0.2) }
    }

    /// Your labels as a nested folder list ("Clients/Acme" shows indented under "Clients").
    static func user(_ labels: [GLabel], account: String) -> [MailFolder] {
        labels.filter { $0.isUserLabel && !$0.name.hasPrefix("Pilot/") }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
            .map { l in
                let parts = l.name.split(separator: "/").map(String.init)
                return MailFolder(account: account, labelID: l.id, name: parts.last ?? l.name, path: l.name,
                                  depth: max(0, parts.count - 1), icon: "folder")
            }
    }
}

// MARK: - Gmail JSON shapes

private struct ThreadList: Decodable, Sendable { let threads: [ThreadRef]?; let nextPageToken: String? }
private struct ThreadRef: Decodable, Sendable { let id: String; let historyId: String? }
private struct ThreadDetail: Decodable, Sendable { let id: String; let historyId: String?; let messages: [GFullMessage]? }
private struct LabelList: Decodable, Sendable { let labels: [GLabel]? }
private struct NewLabel: Encodable, Sendable {
    let name: String
    let labelListVisibility = "labelShow"
    let messageListVisibility = "show"
}
private struct Modify: Encodable, Sendable { let addLabelIds: [String]; let removeLabelIds: [String] }
private struct SendBody: Encodable, Sendable { let raw: String; let threadId: String? }
private struct AttachmentBody: Decodable, Sendable { let data: String? }
private struct Sent: Decodable, Sendable { let id: String; let threadId: String }
struct Profile: Decodable, Sendable {
    let emailAddress: String; let messagesTotal: Int?; let threadsTotal: Int?
    /// (8.5) Gmail's change marker for the whole mailbox: the same as last time means nothing has changed.
    let historyId: String?
}
struct LabelStats: Decodable, Sendable {
    let id: String
    let messagesTotal: Int?
    let messagesUnread: Int?
    let threadsTotal: Int?
    let threadsUnread: Int?
}

/// Wraps the bits of the Gmail API the app needs.
struct GmailAPI {
    let client: GoogleClient
    private let base = "https://gmail.googleapis.com/gmail/v1/users/me"

    func profile() async throws -> Profile {
        try await client.get(Profile.self, "\(base)/profile")
    }

    /// Message and unread counts for one folder/label (e.g. "INBOX").
    func labelStats(_ id: String) async throws -> LabelStats {
        try await client.get(LabelStats.self, "\(base)/labels/\(id)")
    }

    /// One page of conversation IDs matching a search (used for bulk downloading). Up to 500 per page.
    func threadIDs(query: String, pageToken: String?) async throws -> (ids: [String], next: String?) {
        var q: [(String, String)] = [("maxResults", "500")]
        if !query.isEmpty { q.append(("q", query)) }
        if let pageToken { q.append(("pageToken", pageToken)) }
        let list = try await client.get(ThreadList.self, "\(base)/threads", query: q)
        return ((list.threads ?? []).map(\.id), list.nextPageToken)
    }

    /// Conversations matching a label and/or a Gmail search query.
    func threads(labelID: String? = nil, query: String? = nil, max: Int = Config.inboxPageSize) async throws -> [MailThread] {
        var q: [(String, String)] = [("maxResults", "\(max)")]
        if let labelID { q.append(("labelIds", labelID)) }
        if labelID == "SPAM" || labelID == "TRASH" { q.append(("includeSpamTrash", "true")) }
        if let query, !query.isEmpty { q.append(("q", query)) }
        let refs = try await client.get(ThreadList.self, "\(base)/threads", query: q).threads ?? []
        // Conversations that haven't changed since last time (same historyId) come from memory;
        // only new or changed ones are downloaded. A mail check is usually one request instead of ~75.
        var out: [MailThread] = []
        var toFetch: [String] = []
        for ref in refs {
            if let h = ref.historyId, let t = SummaryCache.shared.get("\(client.email)|\(ref.id)", history: h) { out.append(t) }
            else { toFetch.append(ref.id) }
        }
        // Fetch summaries 10 at a time (fast, but stays under Gmail's rate limit).
        // Each one reports success or failure instead of throwing, so one failure never ends the group
        // while the others are still finishing (that crashed the app during a search in 4.4).
        let first = try await summaries(toFetch)
        out += first.got
        var missing = first.failed
        // (8.6) A few that failed get one more try a moment later, and any still failing show the copy
        // from last time, instead of quietly dropping out of the list until a later check.
        if !missing.isEmpty, !out.isEmpty {
            try await Task.sleep(for: .seconds(1), tolerance: .seconds(0.3))
            let again = try await summaries(missing)
            out += again.got
            missing = again.failed
            let older = SummaryCache.shared.entries(for: Set(missing.map { "\(client.email)|\($0)" }))
            out += older
        } else if !missing.isEmpty, let e = first.error {
            throw e          // nothing at all came back: report it (the list keeps what it showed before)
        }
        return out.sorted { $0.date > $1.date }
    }

    /// (8.6) What came back from a batch of summaries, and which ones failed.
    private struct Summaries { var got: [MailThread] = []; var failed: [String] = []; var error: Error? }

    private func summaries(_ ids: [String]) async throws -> Summaries {
        var all = Summaries()
        for start in stride(from: 0, to: ids.count, by: 10) {
            try Task.checkCancellation()
            let chunk = Array(ids[start..<min(start + 10, ids.count)])
            // (8.5.2) Each job stores its own answer (see allAtOnce), to avoid a Swift bug in archived builds.
            let api = self
            let results: [IDAnswer] = await allAtOnce(chunk) { id in
                let answer: IDAnswer
                do { answer = IDAnswer(id: id, result: .success(try await api.summary(id))) }
                catch { answer = IDAnswer(id: id, result: .failure(error)) }
                return answer
            }
            for r in results {
                switch r.result {
                case .success(let t): if let t { all.got.append(t); SummaryCache.shared.put(t) }
                case .failure(let e):
                    all.failed.append(r.id)
                    if all.error == nil { all.error = e }
                }
            }
        }
        return all
    }

    private struct IDAnswer: Sendable { let id: String; let result: Result<MailThread?, Error> }

    func summary(_ id: String) async throws -> MailThread? {
        let d = try await client.get(ThreadDetail.self, "\(base)/threads/\(id)", query: [
            ("format", "metadata"), ("metadataHeaders", "Subject"), ("metadataHeaders", "From"),
            ("metadataHeaders", "List-Unsubscribe"), ("metadataHeaders", "List-Unsubscribe-Post"),
            ("metadataHeaders", "Message-ID"), ("metadataHeaders", "To"), ("metadataHeaders", "Cc")
        ])
        guard let msgs = d.messages, let first = msgs.first, let last = msgs.last else { return nil }
        let subject = first.payload?.header("Subject") ?? ""
        var people: [String] = []
        for m in msgs {
            let n = MIME.displayName(m.payload?.header("From") ?? "")
            if !n.isEmpty && !people.contains(n) { people.append(n) }
        }
        let fromMe = { (m: GFullMessage) in m.labelIds?.contains("SENT") == true }
        let latestIn = msgs.last { !fromMe($0) }
        return MailThread(
            account: client.email, threadID: d.id,
            subject: subject.isEmpty ? "(no subject)" : subject,
            from: MIME.displayName(last.payload?.header("From") ?? ""),
            participants: people,
            snippet: MIME.decodeEntities(last.snippet ?? ""),
            date: Date(timeIntervalSince1970: (Double(last.internalDate ?? "0") ?? 0) / 1000),
            unread: msgs.contains { $0.labelIds?.contains("UNREAD") == true },
            messageCount: msgs.count,
            labelIDs: Set(msgs.flatMap { $0.labelIds ?? [] }),
            fromAddress: MIME.address(latestIn?.payload?.header("From") ?? "").lowercased(),
            unsubscribe: latestIn?.payload?.header("List-Unsubscribe") ?? "",
            oneClickUnsubscribe: (latestIn?.payload?.header("List-Unsubscribe-Post") ?? "").lowercased().contains("one-click"),
            lastFromMe: fromMe(last),
            historyID: d.historyId ?? "",
            messageID: MailDedupe.cleanID(last.payload?.header("Message-ID") ?? last.payload?.header("Message-Id") ?? ""),
            senderAddress: MIME.address(last.payload?.header("From") ?? "").lowercased(),
            recipients: MailDedupe.addresses(last.payload?.header("To"), last.payload?.header("Cc")))
    }

    /// Every message in a conversation, fully decoded.
    func messages(threadID: String) async throws -> [MailMessage] {
        let d = try await client.get(ThreadDetail.self, "\(base)/threads/\(threadID)", query: [("format", "full")])
        return (d.messages ?? []).map { MIME.decode($0, account: client.email) }
    }

    func attachment(messageID: String, attachmentID: String) async throws -> Data {
        let a = try await client.get(AttachmentBody.self, "\(base)/messages/\(messageID)/attachments/\(attachmentID)")
        return a.data.flatMap(MIME.base64url) ?? Data()
    }

    func labels() async throws -> [GLabel] {
        try await client.get(LabelList.self, "\(base)/labels").labels ?? []
    }

    /// Finds or creates a label by name; returns its ID.
    func labelID(named name: String) async throws -> String {
        if let l = try await labels().first(where: { $0.name == name }) { return l.id }
        return try await client.send("POST", "\(base)/labels", body: NewLabel(name: name), returning: GLabel.self).id
    }

    func modify(_ threadID: String, add: [String] = [], remove: [String] = []) async throws {
        _ = try await client.request("POST", "\(base)/threads/\(threadID)/modify",
                                     body: try JSONEncoder().encode(Modify(addLabelIds: add, removeLabelIds: remove)))
    }

    func trash(_ threadID: String) async throws {
        _ = try await client.request("POST", "\(base)/threads/\(threadID)/trash")
    }

    func untrash(_ threadID: String) async throws {
        _ = try await client.request("POST", "\(base)/threads/\(threadID)/untrash")
    }

    /// Sends a message built by `MIME.build`. Pass the thread ID when replying so it stays in the conversation.
    func send(raw: String, threadID: String?) async throws {
        _ = try await client.send("POST", "\(base)/messages/send", body: SendBody(raw: raw, threadId: threadID), returning: Sent.self)
    }

    // MARK: Drafts (4.8): a copy of each Pilot Mail draft in Gmail's Drafts folder. (6.0) Both ways.

    /// Creates a Gmail draft; returns its ID and version.
    func createDraft(raw: String, threadID: String?) async throws -> RemoteDraft {
        try await client.send("POST", "\(base)/drafts", body: DraftBody(id: nil, message: SendBody(raw: raw, threadId: threadID)),
                              returning: DraftRef.self).remote
    }

    /// Replaces a Gmail draft's contents. Returns the ID it has afterwards.
    func updateDraft(_ id: String, raw: String, threadID: String?) async throws -> RemoteDraft {
        try await client.send("PUT", "\(base)/drafts/\(id)", body: DraftBody(id: id, message: SendBody(raw: raw, threadId: threadID)),
                              returning: DraftRef.self).remote
    }

    func deleteDraft(_ id: String) async throws {
        _ = try await client.request("DELETE", "\(base)/drafts/\(id)")
    }

    /// Every draft in the account (up to 500). A draft keeps its ID when edited; its message ID changes,
    /// which is how an edit on the web or your phone is spotted.
    func listDrafts() async throws -> (drafts: [RemoteDraft], complete: Bool) {
        var out: [RemoteDraft] = []
        var token: String?
        for _ in 0..<5 {
            var q: [(String, String)] = [("maxResults", "100")]
            if let token { q.append(("pageToken", token)) }
            let page = try await client.get(DraftList.self, "\(base)/drafts", query: q)
            out += (page.drafts ?? []).map(\.remote)
            token = page.nextPageToken
            if token == nil { return (out, true) }
        }
        return (out, false)
    }

    func fetchDraft(_ id: String) async throws -> RemoteDraftContent {
        let d = try await client.get(DraftFull.self, "\(base)/drafts/\(id)", query: [("format", "full")])
        let m = MIME.decode(d.message, account: client.email)
        // Only a reply belongs in a conversation (a new draft gets a "conversation" of its own in Gmail).
        return RemoteDraftContent(message: m, text: MIME.plainPart(d.message), bcc: d.message.payload?.header("Bcc") ?? "",
                                  replyThreadID: m.references.isEmpty ? nil : m.threadID)
    }
}

private struct DraftBody: Encodable, Sendable { let id: String?; let message: SendBody }
private struct DraftRef: Decodable, Sendable {
    struct Msg: Decodable, Sendable { let id: String }
    let id: String
    let message: Msg?
    var remote: RemoteDraft { RemoteDraft(id: id, version: message?.id ?? "") }
}
private struct DraftList: Decodable, Sendable { let drafts: [DraftRef]?; let nextPageToken: String? }
private struct DraftFull: Decodable, Sendable { let id: String; let message: GFullMessage }

extension MailFolder {
    /// Stands in for "every account in the unified view".
    static let allAccounts = "*"
    var isUnified: Bool { account == Self.allAccounts }

    /// Sent and Deleted Items across all your accounts (Gmail's SENT/TRASH; iCloud's Sent Messages/Deleted Messages).
    static let unified: [MailFolder] = [
        MailFolder(account: allAccounts, labelID: "SENT", name: "Sent", path: "Sent", depth: 0, icon: "paperplane"),
        MailFolder(account: allAccounts, labelID: "TRASH", name: "Deleted Items", path: "Deleted Items", depth: 0, icon: "trash")
    ]
}
