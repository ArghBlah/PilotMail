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
            var headers = lines.compactMap { IMAPHeader.parse($0, mailbox: box) }
            // (6.0) Your replies (in Sent) join the conversations they answer, as in Gmail and Mail.
            let withSent = ![self.mailbox(for: "SENT"), self.mailbox(for: "DRAFT"), self.mailbox(for: "SPAM"),
                             self.mailbox(for: "TRASH")].contains(box)
            if withSent { headers += try self.recentSent(s) }
            var groups = self.clusters(headers)
            if withSent { groups = groups.filter { $0.items.contains { $0.mailbox == box } } }
            groups.sort { $0.items.last!.date > $1.items.last!.date }
            groups = Array(groups.prefix(max))
            try self.fillPreviews(groups.map { $0.items.last! })
            return self.build(groups)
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
            var groups = self.clusters(all)
            groups.sort { $0.items.last!.date > $1.items.last!.date }
            groups = Array(groups.prefix(max))
            try self.fillPreviews(groups.map { $0.items.last! })
            return self.build(groups)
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
        build(clusters(headers)).sorted { $0.date > $1.date }
    }

    // MARK: Conversations (6.0)
    //
    // Two emails are in the same conversation when one names the other in its References or In-Reply-To header,
    // directly or through others in between (so a reply to a reply still finds the first email, even if a
    // program dropped part of the chain). Replies with neither header (a few old programs) join by subject:
    // "Re: Lunch" goes with "Lunch" when it's from someone already in that conversation, or you started it.
    // A conversation keeps the ID it had before 6.0: its oldest email's first reference, or its own ID.

    private func clusters(_ headers: [IMAPHeader]) -> [(id: String, items: [IMAPHeader])] {
        // The same email in two folders (e.g. one you sent yourself) counts once; the first one listed wins.
        var seen = Set<String>()
        let unique = headers.filter { seen.insert($0.messageID).inserted }

        var parent: [String: String] = [:]
        func find(_ x: String) -> String {
            var r = x
            while let p = parent[r], p != r { r = p }
            var y = x
            while let p = parent[y], p != r { parent[y] = r; y = p }
            return r
        }
        func join(_ a: String, _ b: String) {
            if parent[a] == nil { parent[a] = a }
            if parent[b] == nil { parent[b] = b }
            let ra = find(a), rb = find(b)
            if ra != rb { parent[rb] = ra }
        }
        for h in unique {
            join(h.messageID, h.messageID)
            for r in h.refs.prefix(60) { join(h.messageID, r) }
        }

        // Replies without the headers: by subject.
        let me = email.lowercased()
        let address = { (h: IMAPHeader) in MIME.address(h.from).lowercased() }
        var bySubject: [String: [IMAPHeader]] = [:]
        for h in unique {
            let k = Self.baseSubject(h.subject)
            if !k.isEmpty { bySubject[k, default: []].append(h) }
        }
        for h in unique where !h.hasRefs && Self.isReply(h.subject) {
            guard let same = bySubject[Self.baseSubject(h.subject)] else { continue }
            let mine = find(h.messageID)
            let others = Dictionary(grouping: same.filter { find($0.messageID) != mine }, by: { find($0.messageID) })
            for members in others.values {
                guard members.contains(where: { abs($0.date.timeIntervalSince(h.date)) < 60 * 86400 }) else { continue }
                let startedByMe = members.min { $0.date < $1.date }.map(address) == me
                if startedByMe || members.contains(where: { address($0) == address(h) }) {
                    join(members[0].messageID, h.messageID)
                    break
                }
            }
        }

        var groups: [String: [IMAPHeader]] = [:]
        for h in unique { groups[find(h.messageID), default: []].append(h) }
        return groups.values.map { hs in
            let sorted = hs.sorted { $0.date < $1.date }
            return (id: sorted[0].root, items: sorted)
        }
    }

    /// "Re: Fwd: Lunch" → "lunch".
    private static func baseSubject(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespaces).lowercased()
        var changed = true
        while changed {
            changed = false
            for p in ["re:", "fwd:", "fw:", "aw:", "sv:", "wg:"] where t.hasPrefix(p) {
                t = String(t.dropFirst(p.count)).trimmingCharacters(in: .whitespaces)
                changed = true
            }
        }
        return t
    }

    private static func isReply(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces).lowercased()
        return t.hasPrefix("re:") || t.hasPrefix("aw:") || t.hasPrefix("sv:")
    }

    /// Turns grouped emails into conversations and remembers where each email lives.
    private func build(_ groups: [(id: String, items: [IMAPHeader])]) -> [MailThread] {
        var out: [MailThread] = []
        for (root, sorted) in groups {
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
                                  from: MIME.displayName(last.from), participants: people,
                                  snippet: previews[last.messageID] ?? "",
                                  date: last.date, unread: unread, messageCount: sorted.count, labelIDs: labels,
                                  fromAddress: MIME.address(latestIn?.from ?? "").lowercased(),
                                  unsubscribe: latestIn?.listUnsubscribe ?? "",
                                  oneClickUnsubscribe: latestIn?.oneClick ?? false,
                                  lastFromMe: isMe(last),
                                  messageID: last.messageID.hasPrefix("uid-") ? "" : last.messageID.lowercased(),
                                  senderAddress: MIME.address(last.from).lowercased(),
                                  recipients: last.recipients))
        }
        return out
    }

    /// The newest ~200 emails in Sent. Only fetched again when Sent has changed.
    private var sentCache: (key: String, headers: [IMAPHeader])?

    private func recentSent(_ s: IMAPSession) throws -> [IMAPHeader] {
        let sent = mailbox(for: "SENT")
        guard let st = try? s.command("STATUS \(IMAPSession.mailboxArg(sent)) (MESSAGES UIDNEXT)"),
              let l = st.first(where: { $0.text.uppercased().hasPrefix("* STATUS") }) else { return [] }
        let count = IMAPHeader.number(after: "MESSAGES ", in: l.text) ?? 0
        let key = "\(count)|\(IMAPHeader.number(after: "UIDNEXT ", in: l.text) ?? 0)"
        if let c = sentCache, c.key == key { return c.headers }
        var hs: [IMAPHeader] = []
        if count > 0 {
            try s.select(sent)
            let lines = try s.command("FETCH \(Swift.max(1, count - 199)):\(count) (UID FLAGS INTERNALDATE \(IMAPHeader.headerFields))")
            hs = lines.compactMap { IMAPHeader.parse($0, mailbox: sent) }
        }
        sentCache = (key, hs)
        return hs
    }

    // MARK: Preview lines (6.0)
    //
    // The line under each conversation in the list. IMAP doesn't have one ready (Gmail does), so the start of
    // each conversation's newest email is fetched once (8 KB at most) and kept on this Mac, in
    // Application Support/PilotMail/Previews, for the 4,000 most recent emails.

    private var previews: [String: String] = [:]         // message ID -> preview line
    private var previewOrder: [String] = []
    private var previewsLoaded = false

    private struct PreviewFile: Codable { var ids: [String]; var texts: [String] }

    static func previewsURL(for email: String) -> URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PilotMail/Previews", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let safe = String(email.lowercased().map { $0.isLetter || $0.isNumber || $0 == "." || $0 == "@" ? $0 : "_" })
        return dir.appendingPathComponent(safe + ".json")
    }

    private func loadPreviews() {
        guard !previewsLoaded else { return }
        previewsLoaded = true
        guard let data = try? Data(contentsOf: Self.previewsURL(for: email)),
              let f = try? JSONDecoder().decode(PreviewFile.self, from: data), f.ids.count == f.texts.count else { return }
        previewOrder = f.ids
        for (i, id) in f.ids.enumerated() { previews[id] = f.texts[i] }
    }

    private func fillPreviews(_ newest: [IMAPHeader]) throws {
        loadPreviews()
        let missing = newest.filter { previews[$0.messageID] == nil }
        guard !missing.isEmpty else { return }
        let s = try sess()
        for (box, hs) in Dictionary(grouping: missing, by: \.mailbox) {
            guard (try? s.select(box)) != nil else { continue }
            for start in stride(from: 0, to: hs.count, by: 50) {
                let chunk = hs[start..<Swift.min(start + 50, hs.count)]
                let byUID = Dictionary(chunk.map { ($0.uid, $0.messageID) }, uniquingKeysWith: { a, _ in a })
                let set = chunk.map { String($0.uid) }.joined(separator: ",")
                let lines: [IMAPLine]
                do {
                    lines = try s.command("UID FETCH \(set) (UID BODY.PEEK[HEADER.FIELDS (CONTENT-TYPE CONTENT-TRANSFER-ENCODING)] BODY.PEEK[TEXT]<0.8192>)")
                } catch MailError.server { break }            // the server didn't like it: no previews this time
                for line in lines {
                    guard line.text.contains(" FETCH ("), let uid = IMAPHeader.number(after: "UID ", in: line.text),
                          let id = byUID[uid] else { continue }
                    let (head, body) = Self.previewLiterals(line)
                    previews[id] = RawMIME.previewText(headers: head, body: body)
                    previewOrder.append(id)
                }
            }
        }
        // Keep the newest 4,000.
        if previewOrder.count > 4000 {
            for id in previewOrder.prefix(previewOrder.count - 4000) { previews[id] = nil }
            previewOrder.removeFirst(previewOrder.count - 4000)
        }
        let file = PreviewFile(ids: previewOrder, texts: previewOrder.map { previews[$0] ?? "" })
        if let data = try? JSONEncoder().encode(file) { try? data.write(to: Self.previewsURL(for: email), options: .atomic) }
    }

    /// The header and text literals from a preview FETCH, whichever order the server sent them in.
    private static func previewLiterals(_ line: IMAPLine) -> (Data, Data) {
        let t = line.text
        func literal(after label: String) -> Data {
            guard let r = t.range(of: label, options: .caseInsensitive),
                  let close = t[r.upperBound...].firstIndex(of: "]") else { return Data() }
            let rest = t[close...]
            // `]<0> {4096}` then the marker for the literal. A quoted "" (empty) or NIL has no literal.
            guard let brace = rest.firstIndex(of: "{"), let mark = rest.firstIndex(of: "\u{1}"), brace < mark,
                  !rest[..<brace].contains("\""), !rest[..<brace].uppercased().contains("BODY") else { return Data() }
            let index = t[..<mark].filter { $0 == "\u{1}" }.count
            return index < line.literals.count ? line.literals[index] : Data()
        }
        return (literal(after: "BODY[HEADER.FIELDS"), literal(after: "BODY[TEXT]"))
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
            // (6.0) Your replies stay in Sent (they're part of the conversation now), unless it goes to the Trash.
            let sent = self.mailbox(for: "SENT"), keepInSent = target != self.mailbox(for: "TRASH")
            for (box, items) in byBox where box != target && (fromBoxes?.contains(box) ?? true) && !(keepInSent && box == sent) {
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

    func untrash(_ threadID: String) async throws {
        try await modify(threadID, add: ["INBOX"], remove: ["TRASH"])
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
        // Keep a copy in Sent, unless the server already put one there. (8.3) Pilot Mail learns which kind of
        // server this is: if it saves sends itself, wait up to 6 seconds for its copy (so there's never two);
        // if it doesn't, add ours straight away (so sending stays quick).
        let learnedKey = "serverSavesSent|\(email)"
        let saves = UserDefaults.standard.object(forKey: learnedKey) as? Bool
        var waited = 0.0
        var found = false
        if saves != false {
            for pause in [1.5, 1.5, 3.0] {
                try? await Task.sleep(for: .seconds(pause), tolerance: .seconds(pause * 0.2))
                waited += pause
                found = (try? await run { () throws -> Bool in
                    let s = try self.sess()
                    try s.select(self.mailbox(for: "SENT"))
                    return try !s.uidSearch("HEADER Message-ID \(IMAPSession.quote(messageID))").isEmpty
                }) ?? false
                if found { break }
                if saves == nil && waited >= 3 { break }      // first time: don't wait the full 6 seconds to learn
            }
        }
        if found {
            UserDefaults.standard.set(true, forKey: learnedKey)
        } else {
            if saves == nil { UserDefaults.standard.set(false, forKey: learnedKey) }
            try? await run {
                let s = try self.sess()
                let sent = self.mailbox(for: "SENT")
                try s.select(sent)
                if try s.uidSearch("HEADER Message-ID \(IMAPSession.quote(messageID))").isEmpty {
                    try s.append(mailbox: sent, flags: "\\Seen", message: payload)
                }
            }
        }
    }

    private static func rfcNow() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE, d MMM yyyy HH:mm:ss Z"
        return f.string(from: Date())
    }

    // MARK: Drafts (6.0): kept in iCloud's Drafts folder, like Gmail's
    //
    // A draft is one email in the Drafts folder, found by its Message-ID. IMAP can't change an email, so an
    // update adds the new version first and then removes the old one (never zero copies, even if it fails half-way).

    private func newMessageID() -> String {
        "\(UUID().uuidString)@\(email.split(separator: "@").last.map(String.init) ?? "pilotmail.local")"
    }

    func createDraft(raw: String, threadID: String?) async throws -> RemoteDraft {
        guard var data = MIME.base64url(raw) else { throw MailError.server("Couldn't prepare the draft") }
        let mid = newMessageID()
        data = Data("Message-ID: <\(mid)>\r\nDate: \(IMAPService.rfcNow())\r\n".utf8) + data
        let payload = data
        try await run {
            let s = try self.sess()
            let box = self.mailbox(for: "DRAFT")
            do { try s.append(mailbox: box, flags: "\\Draft \\Seen", message: payload) }
            catch MailError.server(let m) where m.uppercased().contains("TRYCREATE") {
                try s.command("CREATE \(IMAPSession.mailboxArg(box))")       // no Drafts folder yet
                try s.append(mailbox: box, flags: "\\Draft \\Seen", message: payload)
            }
        }
        return RemoteDraft(id: mid, version: mid)
    }

    func updateDraft(_ id: String, raw: String, threadID: String?) async throws -> RemoteDraft {
        let new = try await createDraft(raw: raw, threadID: threadID)
        try? await deleteDraft(id)
        return new
    }

    func deleteDraft(_ id: String) async throws {
        try await run {
            let s = try self.sess()
            try s.select(self.mailbox(for: "DRAFT"))
            let uids = try s.uidSearch("HEADER Message-ID \(IMAPSession.quote(id))")
            guard !uids.isEmpty else { return }
            let set = uids.map(String.init).joined(separator: ",")
            try s.command("UID STORE \(set) +FLAGS.SILENT (\\Deleted)")
            try s.command(s.hasUIDPlus ? "UID EXPUNGE \(set)" : "EXPUNGE")
        }
    }

    /// Every draft in the folder (the newest 300). `complete` is false when there were more.
    func listDrafts() async throws -> (drafts: [RemoteDraft], complete: Bool) {
        try await run { () -> (drafts: [RemoteDraft], complete: Bool) in
            let s = try self.sess()
            let box = self.mailbox(for: "DRAFT")
            try s.select(box)       // (no Drafts folder: an error, so nothing here is mistaken for "deleted elsewhere")
            let uids = try s.uidSearch("NOT DELETED")
            let headers = try self.fetchHeaders(Array(uids.suffix(300)), box: box)
            let drafts = headers.filter { !$0.messageID.hasPrefix("uid-") }
                .sorted { $0.date > $1.date }
                .map { RemoteDraft(id: $0.messageID, version: $0.messageID) }
            return (drafts, uids.count <= 300)
        }
    }

    func fetchDraft(_ id: String) async throws -> RemoteDraftContent {
        try await run { () -> RemoteDraftContent in
            let s = try self.sess()
            let box = self.mailbox(for: "DRAFT")
            try s.select(box)
            guard let uid = try s.uidSearch("HEADER Message-ID \(IMAPSession.quote(id))").first,
                  let line = try s.command("UID FETCH \(uid) (UID FLAGS INTERNALDATE BODY.PEEK[])").first(where: { !$0.literals.isEmpty }),
                  let raw = line.literals.first else { throw MailError.notFound }
            let date = IMAPHeader.internalDate(line.text) ?? Date()
            let shaped = RawMIME.gmailShape(raw, id: id, threadID: id, unread: false, date: date)
            self.messageIndex[id] = Loc(box: box, uid: uid)
            self.remember(raw, for: id)                 // so its attachments can be read
            let m = MIME.decode(shaped, account: self.email)
            let thread = RawMIME.ids(in: m.references).first
            return RemoteDraftContent(message: m, text: MIME.plainPart(shaped), bcc: shaped.payload?.header("Bcc") ?? "",
                                      replyThreadID: thread)
        }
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
