import Foundation

// MARK: - The same email in several of your accounts (9.3)
//
// When you write to yourself, or Cc yourself, Gmail keeps a copy in the account that sent it (labelled SENT,
// and in the Inbox) and another in the account that received it. The unified Inbox showed both.
// Both copies share the email's Message-ID, so that's what ties them together.
// Shared by the Mac and the iPhone.

enum MailDedupe {
    /// "<Abc@Host>" → "abc@host".
    static func cleanID(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            .lowercased()
    }

    /// Every address in To and Cc, lowercased.
    static func addresses(_ headers: String?...) -> [String] {
        headers.compactMap { $0 }.flatMap { MIME.splitAddressList($0) }
            .map { MIME.address($0).lowercased() }
            .filter { $0.contains("@") }
    }

    /// One key for every copy of the same email.
    static func key(_ t: MailThread) -> String {
        if let m = t.messageID, !m.isEmpty { return "mid|" + m }
        let slot = Int(t.date.timeIntervalSince1970 / 120)
        return "sfd|\(t.senderAddress ?? t.fromAddress)|\(t.subject.lowercased())|\(slot)"
    }

    /// Keeps one copy per email: the received one (not sent by you) if there is one, else the first.
    /// `twins` maps the kept conversation's ID to the IDs of the copies left out.
    static func collapse(_ threads: [MailThread]) -> (kept: [MailThread], twins: [String: [String]]) {
        var firstIndex: [String: Int] = [:]
        var kept: [MailThread] = []
        var twins: [String: [String]] = [:]
        for t in threads {
            let k = key(t)
            guard let i = firstIndex[k] else {
                firstIndex[k] = kept.count
                kept.append(t)
                continue
            }
            let current = kept[i]
            // Prefer the copy you received over the copy you sent.
            if current.lastFromMe && !t.lastFromMe {
                twins[t.id, default: []] = (twins.removeValue(forKey: current.id) ?? []) + [current.id]
                kept[i] = t
            } else {
                twins[current.id, default: []].append(t.id)
            }
        }
        return (kept, twins)
    }
}
