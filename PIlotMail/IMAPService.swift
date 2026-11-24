import Foundation

/// An IMAP account (e.g. iCloud Mail), speaking the same "label" language as Gmail so the rest of the app doesn't change.
///
/// How Gmail ideas map onto IMAP folders:
/// - Inbox, Archive (= All Mail), Sent, Drafts, Junk (= Spam), Deleted Messages (= Trash), and your own folders.
/// - Archive / Complete / Set Aside / Remind *move* the messages between folders ("Pilot/Set Aside", "Pilot/Reminders").
/// - Unread and Starred are flags on each message.
/// - Conversations are rebuilt from each email's References header (IMAP has no threads of its own).
final class IMAPService: MailService, @unchecked Sendable {
    let email: String
    let settings: IMAPSettings
    private let queue: DispatchQueue

    // Everything below is only touched on `queue`.
    private var session: IMAPSession?
    private var roles: [String: String] = [:]            // "sent", "junk", "trash", "drafts", "archive" -> folder name
    private var mailboxes: [(name: String, attrs: Set<String>)] = []
    private var delimiter = "/"
    private struct Loc: Hashable { let box: String; let uid: Int }
    private var threadIndex: [String: [Loc]] = [:]       // conversation -> where its messages are
    private var messageIndex: [String: Loc] = [:]        // message ID -> where it is
    private var rawCache: [String: Data] = [:]           // recent full emails, for attachments
    private var rawOrder: [String] = []

    init(email: String, settings: IMAPSettings) {
        self.email = email
        self.settings = settings
        // Default priority, always: the system's network threads underneath run at Default, so asking
        // for higher (which a tap in the window would pass along) just makes this thread wait on a
        // lower-priority one. The waiting is on the network anyway, so nothing gets slower.
        queue = DispatchQueue(label: "PilotMail.imap.\(email)", qos: .default)
    }

    var isGmail: Bool { false }

    private var password: String { Keychain.load(IMAPSettings.keychainKey(email)) ?? "" }

    /// The address used to sign in for sending (iCloud wants the full address).
    private var smtpUser: String {
        let u = settings.username.trimmingCharacters(in: .whitespaces)
        if u.isEmpty { return email }
        return u.contains("@") ? u : "\(u)@icloud.com"
    }

    /// Checks the server name and password, receiving and sending, before the account is saved.
    static func test(email: String, settings: IMAPSettings, password: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .default).async(qos: .default, flags: .enforceQoS) {   // see `queue` in init
                do {
                    let s = try IMAPSession(settings: settings, email: email, password: password)
                    s.close()
                    let u = settings.username.trimmingCharacters(in: .whitespaces)
                    try SMTP.test(settings: settings, username: u.isEmpty ? email : (u.contains("@") ? u : "\(u)@icloud.com"), password: password)
                    cont.resume()
                } catch { cont.resume(throwing: error) }
            }
        }
    }

    // MARK: Running work on the connection

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<T, Error>) in
            queue.async(qos: .default, flags: .enforceQoS) {
                do { cont.resume(returning: try self.withSession(work)) }
                catch { cont.resume(throwing: error) }
            }
        }
    }

    /// Connects if needed. If the connection dropped (common after being idle), reconnects once and retries.
    private func withSession<T>(_ work: () throws -> T) throws -> T {
        do {
            try connectIfNeeded()
            return try work()
        } catch {
            switch error {
            case MailError.server, MailError.auth, MailError.notFound: throw error
            default:
                session?.close()
                session = nil
                try connectIfNeeded()
                return try work()
            }
        }
    }

    private func connectIfNeeded() throws {
        guard session == nil else { return }
        session = try IMAPSession(settings: settings, email: email, password: password)
        try discoverFolders()
    }

    private func sess() throws -> IMAPSession {
        guard let session else { throw MailError.closed }
        return session
    }

    // MARK: Folders

    private func discoverFolders() throws {
        let lines = try sess().command("LIST \"\" \"*\"")
        mailboxes = lines.compactMap(parseList)
        let byAttr: [(String, String, [String])] = [
            ("sent", "\\SENT", ["Sent Messages", "Sent", "Sent Items"]),
            ("junk", "\\JUNK", ["Junk", "Spam", "Junk E-mail"]),
            ("trash", "\\TRASH", ["Deleted Messages", "Trash", "Deleted Items"]),
            ("drafts", "\\DRAFTS", ["Drafts"]),
            ("archive", "\\ARCHIVE", ["Archive", "Archives"])
        ]
        for (role, attr, names) in byAttr {
            if let m = mailboxes.first(where: { $0.attrs.contains(attr) }) { roles[role] = m.name; continue }
            if let m = mailboxes.first(where: { mb in names.contains { $0.caseInsensitiveCompare(mb.name) == .orderedSame } }) {
                roles[role] = m.name
            }
        }
        if roles["archive"] == nil {
            _ = try? sess().command("CREATE \(IMAPSession.mailboxArg("Archive"))")
            roles["archive"] = "Archive"
            mailboxes.append(("Archive", []))
        }
    }

    /// `* LIST (\HasNoChildren \Sent) "/" "Sent Messages"`
    private func parseList(_ line: IMAPLine) -> (name: String, attrs: Set<String>)? {
        guard line.text.uppercased().hasPrefix("* LIST"), let open = line.text.firstIndex(of: "("),
              let close = line.text[open...].firstIndex(of: ")") else { return nil }
        let attrs = Set(line.text[line.text.index(after: open)..<close].uppercased().split(separator: " ").map(String.init))
        var rest = line.text[line.text.index(after: close)...].trimmingCharacters(in: .whitespaces)
        // Hierarchy delimiter: "/" or NIL.
        if rest.hasPrefix("\"") {
            let chars = Array(rest)
            var i = 1
            if i < chars.count && chars[i] == "\\" { i += 1 }
            if i < chars.count { delimiter = String(chars[i]) }
            let end = rest.index(rest.startIndex, offsetBy: min(chars.count, i + 2))
            rest = String(rest[end...]).trimmingCharacters(in: .whitespaces)
        } else if rest.uppercased().hasPrefix("NIL") {
            rest = String(rest.dropFirst(3)).trimmingCharacters(in: .whitespaces)
        }
        var name: String
        if rest.hasPrefix("\u{1}"), let lit = line.literals.first {
            name = String(data: lit, encoding: .utf8) ?? latin1(lit)
        } else if rest.hasPrefix("\"") && rest.hasSuffix("\"") && rest.count >= 2 {
            name = String(rest.dropFirst().dropLast()).replacingOccurrences(of: "\\\"", with: "\"").replacingOccurrences(of: "\\\\", with: "\\")
        } else {
            name = rest
        }
        name = MUTF7.decode(name)
        return name.isEmpty ? nil : (name, attrs)
    }

    /// Gmail-style label ID → IMAP folder name.
    private func mailbox(for labelID: String?) -> String {
        switch labelID {
        case nil: return roles["archive"] ?? "Archive"
        case "INBOX": return "INBOX"
        case "SPAM": return roles["junk"] ?? "Junk"
        case "TRASH": return roles["trash"] ?? "Deleted Messages"
        case "SENT": return roles["sent"] ?? "Sent Messages"
        case "DRAFT": return roles["drafts"] ?? "Drafts"
        default: return labelID!
        }
    }

    /// IMAP folder name → Gmail-style label ID (the reverse of `mailbox(for:)`).
    private func label(for box: String) -> String? {
        if box.uppercased() == "INBOX" { return "INBOX" }
        if box == roles["archive"] { return nil }
        if box == roles["junk"] { return "SPAM" }
        if box == roles["trash"] { return "TRASH" }
        if box == roles["sent"] { return "SENT" }
        if box == roles["drafts"] { return "DRAFT" }
        return box
    }

    private func isPilotBox(_ name: String) -> Bool { name == "Pilot" || name.hasPrefix("Pilot\(delimiter)") }

    private var userBoxes: [(name: String, attrs: Set<String>)] {
        let special = Set(roles.values).union(["INBOX"])
        return mailboxes.filter { !special.contains($0.name) && $0.name.uppercased() != "INBOX"
            && !$0.attrs.contains("\\NOSELECT") && !$0.attrs.contains("\\NONEXISTENT") && !isPilotBox($0.name) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    func folders() async throws -> [MailFolder] {
        try await run {
            var out: [MailFolder] = [
                MailFolder(account: self.email, labelID: "INBOX", name: "Inbox", path: "Inbox", depth: 0, icon: "tray"),
                MailFolder(account: self.email, labelID: "SENT", name: "Sent", path: "Sent", depth: 0, icon: "paperplane"),
                MailFolder(account: self.email, labelID: "DRAFT", name: "Drafts", path: "Drafts", depth: 0, icon: "doc"),
                MailFolder(account: self.email, labelID: nil, name: "Archive", path: "Archive", depth: 0, icon: "archivebox"),
                MailFolder(account: self.email, labelID: "SPAM", name: "Junk", path: "Junk", depth: 0, icon: "xmark.octagon"),
                MailFolder(account: self.email, labelID: "TRASH", name: "Trash", path: "Trash", depth: 0, icon: "trash")
            ]
            for b in self.userBoxes {
                let parts = b.name.components(separatedBy: self.delimiter)
                out.append(MailFolder(account: self.email, labelID: b.name, name: parts.last ?? b.name,
                                      path: parts.joined(separator: "/"), depth: max(0, parts.count - 1), icon: "folder"))
            }
            return out
        }
    }

    func labels() async throws -> [GLabel] {
        try await run {
            self.userBoxes.map { GLabel(id: $0.name, name: $0.name.replacingOccurrences(of: self.delimiter, with: "/"), type: "user") }
        }
    }

    /// The app's own folders ("Pilot/Set Aside", "Pilot/Reminders"), created the first time.
    func labelID(named name: String) async throws -> String {
        try await run {
            let real = name.replacingOccurrences(of: "/", with: self.delimiter)
            if !self.mailboxes.contains(where: { $0.name == real }) {
                if let parent = real.components(separatedBy: self.delimiter).first, parent != real,
                   !self.mailboxes.contains(where: { $0.name == parent }) {
                    _ = try? self.sess().command("CREATE \(IMAPSession.mailboxArg(parent))")
                }
                do { try self.sess().command("CREATE \(IMAPSession.mailboxArg(real))") }
                catch MailError.server(let m) where m.uppercased().contains("EXIST") { }
                self.mailboxes.append((real, []))
            }
            return real
        }
    }

    // MARK: Listing conversations

    func threads(labelID: String?, query: String?, max: Int) async throws -> [MailThread] {
        if let query, !query.isEmpty, let expr = SearchExpr.parse(query) { return try await search(expr, max: max) }
        return try await run {
            let box = self.mailbox(for: labelID)
            let s = try self.sess()
            let exists = try s.select(box)
            guard exists > 0 else { return [] }
            let first = Swift.max(1, exists - max * 3 + 1)
            let lines = try s.command("FETCH \(first):\(exists) (UID FLAGS INTERNALDATE \(IMAPHeader.headerFields))")
            let headers = lines.compactMap { IMAPHeader.parse($0, mailbox: box) }
            return Array(self.group(headers).prefix(max))
        }
    }

    func search(_ expr: SearchExpr, max: Int) async throws -> [MailThread] {
        try await run {
            let s = try self.sess()
            let criteria = expr.imap
            let charset = criteria.allSatisfy(\.isASCII) ? "" : "CHARSET UTF-8 "
            var all: [IMAPHeader] = []
            for box in NSOrderedSet(array: ["INBOX", self.mailbox(for: nil), self.mailbox(for: "SENT")]).array as! [String] {
                guard (try? s.select(box)) != nil else { continue }
                let uids = try s.uidSearch(charset + criteria).suffix(150)
                all += try self.fetchHeaders(Array(uids), box: box)
            }
            return Array(self.group(all).prefix(max))
        }
    }

    /// Conversation IDs in your mail since a date (nil = everything), for "Download mail".
    func allThreadIDs(since: Date?) async throws -> [String] {
        try await run {
            let s = try self.sess()
            var boxes = ["INBOX", self.mailbox(for: nil)]
            boxes += self.mailboxes.map(\.name).filter(self.isPilotBox)
            boxes += self.userBoxes.map(\.name)
            var ids: [String] = []
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "d-MMM-yyyy"
            for box in NSOrderedSet(array: boxes).array as! [String] {
                guard (try? s.select(box)) != nil else { continue }
                let uids = try s.uidSearch(since.map { "SINCE \(f.string(from: $0))" } ?? "ALL")
                let threads = self.group(try self.fetchHeaders(uids, box: box))
                ids += threads.map(\.threadID).filter { !ids.contains($0) }
            }
            return ids
        }
    }

    private func fetchHeaders(_ uids: [Int], box: String) throws -> [IMAPHeader] {
        var out: [IMAPHeader] = []
        for start in stride(from: 0, to: uids.count, by: 300) {
            let set = uids[start..<min(start + 300, uids.count)].map(String.init).joined(separator: ",")
            let lines = try sess().command("UID FETCH \(set) (UID FLAGS INTERNALDATE \(IMAPHeader.headerFields))")
            out += lines.compactMap { IMAPHeader.parse($0, mailbox: box) }
        }
        return out
    }

    /// Groups emails into conversations and remembers where each one lives.
    private func group(_ headers: [IMAPHeader]) -> [MailThread] {
        var byRoot: [String: [IMAPHeader]] = [:]
        for h in headers { byRoot[h.root, default: []].append(h) }
        var out: [MailThread] = []
        for (root, hs) in byRoot {
            let sorted = hs.sorted { $0.date < $1.date }
            threadIndex[root] = sorted.map { Loc(box: $0.mailbox, uid: $0.uid) }
            for h in sorted { messageIndex[h.messageID] = Loc(box: h.mailbox, uid: h.uid) }
            var people: [String] = []
            for h in sorted {
                let n = MIME.displayName(h.from)
                if !n.isEmpty && !people.contains(n) { people.append(n) }
            }
            let unread = sorted.contains { !$0.seen }
            var labels = Set(sorted.compactMap { self.label(for: $0.mailbox) })
            if unread { labels.insert("UNREAD") }
            if sorted.contains(where: \.flagged) { labels.insert("STARRED") }
            let last = sorted.last!
            let subject = sorted.first!.subject
            let isMe = { (h: IMAPHeader) in MIME.address(h.from).lowercased() == self.email.lowercased() }
            let latestIn = sorted.last { !isMe($0) }
            out.append(MailThread(account: email, threadID: root,
                                  subject: subject.isEmpty ? "(no subject)" : subject,
                                  from: MIME.displayName(last.from), participants: people, snippet: "",
                                  date: last.date, unread: unread, messageCount: sorted.count, labelIDs: labels,
                                  fromAddress: MIME.address(latestIn?.from ?? "").lowercased(),
                                  unsubscribe: latestIn?.listUnsubscribe ?? "",
                                  oneClickUnsubscribe: latestIn?.oneClick ?? false,
                                  lastFromMe: isMe(last)))
        }
        return out.sorted { $0.date > $1.date }
    }

    // MARK: Finding messages again

    /// Folders to look in when we don't know where a conversation is (e.g. right after launch).
    private var searchOrder: [String] {
        var boxes = ["INBOX"] + mailboxes.map(\.name).filter(isPilotBox)
        boxes += [mailbox(for: nil), mailbox(for: "SENT"), mailbox(for: "SPAM"), mailbox(for: "TRASH")]
        return NSOrderedSet(array: boxes).array as! [String]
    }

    private func locate(_ threadID: String) throws -> [Loc] {
        if let l = threadIndex[threadID], !l.isEmpty { return l }
        if threadID.hasPrefix("uid-") { return [] }
        let s = try sess()
        let q = IMAPSession.quote(threadID)
        for box in searchOrder {
            guard (try? s.select(box)) != nil else { continue }
            let uids = try s.uidSearch("OR OR HEADER Message-ID \(q) HEADER References \(q) HEADER In-Reply-To \(q)")
            if !uids.isEmpty {
                let locs = uids.map { Loc(box: box, uid: $0) }
                threadIndex[threadID] = locs
                return locs
            }
        }
        return []
    }

    private func locateMessage(_ messageID: String) throws -> Loc {
        if let l = messageIndex[messageID] { return l }
        let s = try sess()
        for box in searchOrder {
            guard (try? s.select(box)) != nil else { continue }
            if let uid = try s.uidSearch("HEADER Message-ID \(IMAPSession.quote(messageID))").first {
                messageIndex[messageID] = Loc(box: box, uid: uid)
                return Loc(box: box, uid: uid)
            }
        }
        throw MailError.notFound
    }

    // MARK: Reading

    func messages(threadID: String) async throws -> [MailMessage] {
        try await run {
            let locs = try self.locate(threadID)
            guard !locs.isEmpty else { throw MailError.notFound }
            let s = try self.sess()
            var out: [MailMessage] = []
            for (box, items) in Dictionary(grouping: locs, by: \.box) {
                try s.select(box)
                let set = items.map { String($0.uid) }.joined(separator: ",")
                for line in try s.command("UID FETCH \(set) (UID FLAGS INTERNALDATE BODY.PEEK[])") {
                    if let m = self.message(from: line, box: box, threadID: threadID) { out.append(m) }
                }
            }
            return out.sorted { $0.date < $1.date }
        }
    }

    private func message(from line: IMAPLine, box: String, threadID: String) -> MailMessage? {
        guard line.text.contains(" FETCH ("), let uid = IMAPHeader.number(after: "UID ", in: line.text),
              let raw = line.literals.first else { return nil }
        let flags = IMAPHeader.flagList(line.text)
        let head = RawMIME.parse(raw)
        let mid = head.header("Message-ID") ?? ""
        let id = mid.isEmpty ? "uid-\(box)-\(uid)" : RawMIME.cleanID(mid)
        let date = IMAPHeader.internalDate(line.text) ?? IMAPHeader.rfcDate(head.header("Date") ?? "") ?? Date()
        let shaped = RawMIME.gmailShape(raw, id: id, threadID: threadID, unread: !flags.contains("\\SEEN"), date: date)
        messageIndex[id] = Loc(box: box, uid: uid)
        remember(raw, for: id)
        return MIME.decode(shaped, account: email)
    }

    private func remember(_ raw: Data, for id: String) {
        rawCache[id] = raw
        rawOrder.removeAll { $0 == id }
        rawOrder.append(id)
        while rawOrder.count > 15 { rawCache[rawOrder.removeFirst()] = nil }
    }

    func attachment(messageID: String, attachmentID: String) async throws -> Data {
        try await run {
            var raw = self.rawCache[messageID]
            if raw == nil {
                let loc = try self.locateMessage(messageID)
                let s = try self.sess()
                try s.select(loc.box)
                raw = try s.command("UID FETCH \(loc.uid) (UID BODY.PEEK[])").first { !$0.literals.isEmpty }?.literals.first
                if let raw { self.remember(raw, for: messageID) }
            }
            guard let raw, let data = RawMIME.partData(raw, path: attachmentID) else { throw MailError.notFound }
            return data
        }
    }

    // MARK: Changing things

    func modify(_ threadID: String, add: [String], remove: [String]) async throws {
        try await run {
            let locs = try self.locate(threadID)
            guard !locs.isEmpty else { return }
            let s = try self.sess()
            let flagOnly: Set<String> = ["UNREAD", "STARRED", "IMPORTANT"]
            var plus: [String] = [], minus: [String] = []
            if add.contains("UNREAD") { minus.append("\\Seen") }
            if remove.contains("UNREAD") { plus.append("\\Seen") }
            if add.contains("STARRED") { plus.append("\\Flagged") }
            if remove.contains("STARRED") { minus.append("\\Flagged") }
            let byBox = Dictionary(grouping: locs, by: \.box)
            if !plus.isEmpty || !minus.isEmpty {
                for (box, items) in byBox {
                    try s.select(box)
                    let set = items.map { String($0.uid) }.joined(separator: ",")
                    if !plus.isEmpty { try s.command("UID STORE \(set) +FLAGS.SILENT (\(plus.joined(separator: " ")))") }
                    if !minus.isEmpty { try s.command("UID STORE \(set) -FLAGS.SILENT (\(minus.joined(separator: " ")))") }
                }
            }
            // Folder changes: adding a label = move there; only removing (e.g. Archive) = move to Archive.
            let moves = add.filter { !flagOnly.contains($0) }
            let leaving = remove.filter { !flagOnly.contains($0) }
            var target: String?
            var fromBoxes: Set<String>?   // nil = move from anywhere
            if let t = moves.first { target = self.mailbox(for: t) }
            else if !leaving.isEmpty {
                target = self.mailbox(for: nil)
                fromBoxes = Set(leaving.map { self.mailbox(for: $0) })
            }
            guard let target else { return }
            var moved = false
            for (box, items) in byBox where box != target && (fromBoxes?.contains(box) ?? true) {
                try s.select(box)
                try s.move(uids: items.map(\.uid), to: target)
                for l in items { self.messageIndex = self.messageIndex.filter { $0.value != l } }
                moved = true
            }
            if moved { self.threadIndex[threadID] = nil }
        }
    }

    func setMessageUnread(_ message: MailMessage, _ unread: Bool) async throws {
        try await run {
            let loc = try self.locateMessage(message.id)
            let s = try self.sess()
            try s.select(loc.box)
            try s.command("UID STORE \(loc.uid) \(unread ? "-" : "+")FLAGS.SILENT (\\Seen)")
        }
    }

    func trash(_ threadID: String) async throws {
        try await modify(threadID, add: ["TRASH"], remove: [])
    }

    // MARK: Sending

    func send(raw: String, threadID: String?) async throws {
        guard var data = MIME.base64url(raw) else { throw MailError.server("Couldn't prepare the message") }
        // Give it a Message-ID, so replies thread and we can tell whether it reached Sent.
        let domain = email.split(separator: "@").last.map(String.init) ?? "pilotmail.local"
        let messageID = "\(UUID().uuidString)@\(domain)"
        data = Data("Message-ID: <\(messageID)>\r\nDate: \(IMAPService.rfcNow())\r\n".utf8) + data

        let settings = settings, user = smtpUser, pass = password, from = email, payload = data
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .default).async(qos: .default, flags: .enforceQoS) {   // see `queue` in init
                do { try SMTP.send(raw: payload, from: from, settings: settings, username: user, password: pass); cont.resume() }
                catch { cont.resume(throwing: error) }
            }
        }
        // Keep a copy in Sent, unless the server already put one there.
        try? await Task.sleep(for: .seconds(2))
        try? await run {
            let s = try self.sess()
            let sent = self.mailbox(for: "SENT")
            try s.select(sent)
            if try s.uidSearch("HEADER Message-ID \(IMAPSession.quote(messageID))").isEmpty {
                try s.append(mailbox: sent, flags: "\\Seen", message: payload)
            }
        }
    }

    private static func rfcNow() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        return f.string(from: Date())
    }

    // MARK: Counts for Insights

    func counts() async throws -> MailCounts {
        try await run {
            let s = try self.sess()
            func status(_ box: String) -> (Int?, Int?) {
                guard let lines = try? s.command("STATUS \(IMAPSession.mailboxArg(box)) (MESSAGES UNSEEN)"),
                      let l = lines.first(where: { $0.text.uppercased().hasPrefix("* STATUS") }) else { return (nil, nil) }
                return (IMAPHeader.number(after: "MESSAGES ", in: l.text), IMAPHeader.number(after: "UNSEEN ", in: l.text))
            }
            var c = MailCounts()
            let inbox = status("INBOX")
            c.inbox = inbox.0
            c.inboxUnread = inbox.1
            let skip = Set([self.mailbox(for: "SPAM"), self.mailbox(for: "TRASH")])
            var total = 0
            for b in self.mailboxes where !skip.contains(b.name) && !b.attrs.contains("\\NOSELECT") {
                total += status(b.name).0 ?? 0
            }
            c.messages = total
            return c
        }
    }
}
