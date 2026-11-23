import Foundation

/// Message counts for Settings → Insights.
struct MailCounts: Sendable {
    var messages: Int?
    var threads: Int?
    var inbox: Int?
    var inboxUnread: Int?
}

/// What the app needs from a mail account, whether it's Gmail (Google's API) or IMAP (e.g. iCloud).
///
/// Everything speaks Gmail's "label" language, so the rest of the app doesn't care which kind it is:
/// "INBOX", "UNREAD", "STARRED", "SPAM", "TRASH", "SENT", "DRAFT", nil = All Mail / Archive,
/// and any other ID is a label (Gmail) or folder name (IMAP). IMAP translates these into folder moves and flags.
protocol MailService: Sendable {
    var isGmail: Bool { get }
    func threads(labelID: String?, query: String?, max: Int) async throws -> [MailThread]
    func search(_ expr: SearchExpr, max: Int) async throws -> [MailThread]
    func messages(threadID: String) async throws -> [MailMessage]
    func attachment(messageID: String, attachmentID: String) async throws -> Data
    func labels() async throws -> [GLabel]
    func folders() async throws -> [MailFolder]
    func labelID(named name: String) async throws -> String
    func modify(_ threadID: String, add: [String], remove: [String]) async throws
    /// Marks one message (not the whole conversation) read or unread.
    func setMessageUnread(_ message: MailMessage, _ unread: Bool) async throws
    func trash(_ threadID: String) async throws
    func send(raw: String, threadID: String?) async throws
    func counts() async throws -> MailCounts
}

extension SearchExpr: @unchecked Sendable {}

private struct MessageModify: Encodable, Sendable { let addLabelIds: [String]; let removeLabelIds: [String] }

// GmailAPI only holds a GoogleClient (an actor), so it is safe to share between tasks.
extension GmailAPI: @unchecked Sendable {}

extension GmailAPI: MailService {
    var isGmail: Bool { true }

    func search(_ expr: SearchExpr, max: Int) async throws -> [MailThread] {
        try await threads(labelID: nil, query: expr.gmail, max: max)
    }

    func folders() async throws -> [MailFolder] {
        let all = try await labels()
        return MailFolder.system(for: client.email) + MailFolder.user(all, account: client.email)
    }

    func setMessageUnread(_ message: MailMessage, _ unread: Bool) async throws {
        let body = MessageModify(addLabelIds: unread ? ["UNREAD"] : [], removeLabelIds: unread ? [] : ["UNREAD"])
        _ = try await client.request("POST", "https://gmail.googleapis.com/gmail/v1/users/me/messages/\(message.id)/modify",
                                     body: try JSONEncoder().encode(body))
    }

    func counts() async throws -> MailCounts {
        var c = MailCounts()
        if let p = try? await profile() { c.messages = p.messagesTotal; c.threads = p.threadsTotal }
        if let i = try? await labelStats("INBOX") { c.inbox = i.threadsTotal; c.inboxUnread = i.threadsUnread }
        return c
    }
}
