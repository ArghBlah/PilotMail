import Foundation
import AppKit
import Network
import Observation

struct PilotMapBackLink: Codable, Hashable, Identifiable, Sendable {
    var id: String { "\(kind)|\(targetID)|\(topicID)" }
    var kind: String        // "todo" or "calendar"
    var targetID: String    // todoID, eventID, or seriesKey
    var seriesKey: String?
    var mapTitle: String
    var topicID: String
    var topicTitle: String
    var deepLinkURL: String // pilotmap://open?map=...&topic=...
}

/// Localhost-only HTTP bridge (`127.0.0.1:48721`) allowing PilotMap to read/link emails, folders,
/// two-way to-dos, and calendar events safely within PilotMail's App Sandbox.
@MainActor
@Observable
final class PilotMapBridge {
    static let shared = PilotMapBridge()
    static let port: UInt16 = 48721
    static let changedNotification = Notification.Name("com.ErikSebellinRoss.PilotMail.bridgeDidChange")
    static let tokenRequestNotification = Notification.Name("com.ErikSebellinRoss.PilotMap.requestBridgeToken")

    private var listener: NWListener?
    private weak var model: AppModel?
    private var notifyDebounceTask: Task<Void, Never>?
    @ObservationIgnored private nonisolated(unsafe) var tokenRequestObserver: NSObjectProtocol?

    private var bridgeToken: String = ""
    var requestedSidebar: SidebarItem?
    private(set) var backLinks: [PilotMapBackLink] = []

    private let linksDefaultsKey = "pilotMapBackLinks.v1"

    private init() {
        if let data = UserDefaults.standard.data(forKey: linksDefaultsKey),
           let decoded = try? JSONDecoder().decode([PilotMapBackLink].self, from: data) {
            backLinks = decoded
        }
    }

    func start(model: AppModel) {
        self.model = model
        loadOrCreateBridgeToken()
        if tokenRequestObserver == nil {
            tokenRequestObserver = DistributedNotificationCenter.default().addObserver(
                forName: Self.tokenRequestNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sendBridgeTokenToPilotMap()
                }
            }
        }
        guard listener == nil else { return }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let port = NWEndpoint.Port(rawValue: Self.port)!
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)
            let nwListener = try NWListener(using: params)
            nwListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            nwListener.stateUpdateHandler = { state in
                if case .failed = state {
                    Task { @MainActor in
                        self.listener?.cancel()
                        self.listener = nil
                    }
                }
            }
            nwListener.start(queue: .global(qos: .utility))
            self.listener = nwListener
            notifyBridgeChanged()
        } catch {
            // Port busy or unavailable; silently skip so PilotMail keeps running normally
        }
    }

    deinit {
        if let tokenRequestObserver {
            DistributedNotificationCenter.default().removeObserver(tokenRequestObserver)
        }
    }

    private func sendBridgeTokenToPilotMap() {
        guard !bridgeToken.isEmpty else { return }
        var comps = URLComponents()
        comps.scheme = "pilotmap"
        comps.host = "pair-bridge"
        comps.queryItems = [URLQueryItem(name: "token", value: bridgeToken)]
        guard let url = comps.url else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        NSWorkspace.shared.open(url, configuration: cfg) { _, _ in }
    }

    private func loadOrCreateBridgeToken() {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let dir = appSupport.appendingPathComponent("PilotMail", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let tokenURL = dir.appendingPathComponent("bridge-token.secret")
        if let existing = try? String(contentsOf: tokenURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 32 {
            bridgeToken = existing
            return
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        if (try? Data(token.utf8).write(to: tokenURL, options: .atomic)) != nil {
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenURL.path)
            bridgeToken = token
        }
    }

    private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= ab[i] ^ bb[i]
        }
        return diff == 0
    }

    // MARK: - Back-links

    private func persistLinks() {
        if let data = try? JSONEncoder().encode(backLinks) {
            UserDefaults.standard.set(data, forKey: linksDefaultsKey)
        }
    }

    func backLink(forTodoID id: String) -> PilotMapBackLink? {
        backLinks.first { $0.kind == "todo" && $0.targetID == id }
    }

    func transferBackLinks(fromTodoID oldID: String, toTodoID newID: String) {
        var changed = false
        for i in backLinks.indices where backLinks[i].kind == "todo" && backLinks[i].targetID == oldID {
            backLinks[i].targetID = newID
            changed = true
        }
        if changed {
            persistLinks()
        }
    }

    func backLink(forEventID id: String, seriesKey: String?) -> PilotMapBackLink? {
        if let s = seriesKey, let hit = backLinks.first(where: { $0.kind == "calendar" && ($0.targetID == s || $0.seriesKey == s) }) {
            return hit
        }
        return backLinks.first { $0.kind == "calendar" && $0.targetID == id }
    }

    func openBackLink(_ link: PilotMapBackLink) {
        guard let url = URL(string: link.deepLinkURL) else { return }
        NSWorkspace.shared.open(url)
    }

    /// Sends an email directly to PilotMap via `pilotmap://capture-email?...` (Phase L4 8.7).
    func sendEmailToPilotMap(
        conversationKey: String,
        account: String,
        subject: String,
        fromName: String,
        fromAddress: String,
        messageIDHeader: String?
    ) {
        var comps = URLComponents()
        comps.scheme = "pilotmap"
        comps.host = "capture-email"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "key", value: conversationKey),
            URLQueryItem(name: "account", value: account),
            URLQueryItem(name: "subject", value: subject),
            URLQueryItem(name: "fromName", value: fromName),
            URLQueryItem(name: "fromAddress", value: fromAddress)
        ]
        if let mid = messageIDHeader, !mid.isEmpty {
            items.append(URLQueryItem(name: "messageID", value: mid))
        }
        if !bridgeToken.isEmpty {
            items.append(URLQueryItem(name: "bridgeToken", value: bridgeToken))
        }
        comps.queryItems = items
        if let url = comps.url {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Change Notification

    func notifyBridgeChanged() {
        notifyDebounceTask?.cancel()
        notifyDebounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            DistributedNotificationCenter.default().postNotificationName(
                Self.changedNotification,
                object: nil,
                userInfo: nil,
                deliverImmediately: true
            )
        }
    }

    // MARK: - HTTP Connection Handling

    private nonisolated func handleConnection(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .utility))
        receiveRequest(conn: conn, buffer: Data())
    }

    private nonisolated func receiveRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let chunk { buf.append(chunk) }

            if let parsed = Self.tryParseHTTPRequest(buf) {
                Task { @MainActor in
                    let (status, body) = await self.route(parsed)
                    Self.sendHTTPResponse(conn: conn, status: status, jsonBody: body)
                }
                return
            }

            if isComplete || error != nil || buf.count > 2_000_000 {
                Self.sendHTTPResponse(conn: conn, status: "400 Bad Request", jsonBody: Data("{\"error\":\"invalid request\"}".utf8))
                return
            }

            self.receiveRequest(conn: conn, buffer: buf)
        }
    }

    private struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private nonisolated static func tryParseHTTPRequest(_ data: Data) -> HTTPRequest? {
        let sep = Data("\r\n\r\n".utf8)
        guard let headerEnd = data.range(of: sep) else { return nil }
        guard let headerStr = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var contentLength = 0
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
                if name == "content-length", let n = Int(value) {
                    contentLength = n
                }
            }
        }

        let bodyStart = headerEnd.upperBound
        let availableBody = data.count - bodyStart
        guard availableBody >= contentLength else { return nil }
        let body = data.subdata(in: bodyStart..<(bodyStart + contentLength))

        var path = rawTarget
        var query: [String: String] = [:]
        if let comps = URLComponents(string: "http://127.0.0.1\(rawTarget)") {
            path = comps.path
            for item in comps.queryItems ?? [] {
                query[item.name] = item.value ?? ""
            }
        }
        return HTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
    }

    private nonisolated static func sendHTTPResponse(conn: NWConnection, status: String, jsonBody: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(jsonBody.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(jsonBody)
        conn.send(content: response, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    // MARK: - Routing

    private func encodeJSON<T: Encodable>(_ value: T) -> Data {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return (try? enc.encode(value)) ?? Data("{}".utf8)
    }

    private func makeDecoder() -> JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    private func route(_ req: HTTPRequest) async -> (String, Data) {
        // Reject OPTIONS and browser cross-origin/fetch requests (CSRF / DNS rebinding defense)
        if req.method == "OPTIONS" ||
           req.headers["origin"] != nil ||
           req.headers["sec-fetch-site"] != nil ||
           req.headers["sec-fetch-mode"] != nil ||
           req.headers["referer"] != nil {
            return ("403 Forbidden", encodeJSON(["error": "Cross-origin requests are not allowed"]))
        }
        if let host = req.headers["host"]?.lowercased(),
           host != "127.0.0.1:\(Self.port)" && host != "localhost:\(Self.port)" {
            return ("403 Forbidden", encodeJSON(["error": "Invalid host header"]))
        }
        // Require shared per-user secret token paired via pilotmap://pair-bridge
        guard !bridgeToken.isEmpty,
              let provided = req.headers["x-pilotmap-token"],
              constantTimeEquals(provided, bridgeToken) else {
            return ("401 Unauthorized", encodeJSON(["error": "Unauthorized"]))
        }
        guard let model else {
            return ("503 Service Unavailable", encodeJSON(["error": "PilotMail not ready"]))
        }

        switch (req.method, req.path) {
        case ("GET", "/status"):
            struct StatusResponse: Encodable {
                let ok: Bool
                let app: String
                let version: String
                let accountCount: Int
                let todoCount: Int
                let eventCount: Int
            }
            let ver = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.0"
            return ("200 OK", encodeJSON(StatusResponse(
                ok: true,
                app: "PilotMail",
                version: ver,
                accountCount: model.accounts.count,
                todoCount: model.todoStore.liveTodos.count,
                eventCount: model.calendar.events.count
            )))

        case ("GET", "/folders"):
            struct FolderDTO: Encodable {
                let account: String
                let id: String
                let labelID: String?
                let name: String
                let path: String
                let isLabel: Bool
            }
            var out: [FolderDTO] = []
            for acc in model.accounts {
                let list = model.folders[acc.email] ?? MailFolder.system(for: acc.email)
                for f in list {
                    let isSystem = ["INBOX", "STARRED", "IMPORTANT", "SENT", "DRAFT", "SPAM", "TRASH"].contains(f.labelID ?? "") || f.labelID == nil
                    out.append(FolderDTO(
                        account: f.account,
                        id: f.id,
                        labelID: f.labelID,
                        name: f.name,
                        path: f.path,
                        isLabel: !isSystem
                    ))
                }
            }
            return ("200 OK", encodeJSON(["folders": out]))

        case ("GET", "/emails"):
            return await handleGetEmails(req: req, model: model)

        case ("GET", "/email"):
            return await handleGetEmailSnapshot(req: req, model: model)

        case ("GET", "/todos"):
            return ("200 OK", encodeJSON(["todos": model.todoStore.liveTodos.map { Self.makeTodoDTO($0) }]))

        case ("POST", "/todos"):
            return handlePostTodo(req: req, model: model)

        case ("GET", "/calendar"):
            return handleGetCalendar(model: model)

        case ("POST", "/links"):
            return handlePostLink(req: req)

        case ("DELETE", "/links"):
            return handleDeleteLink(req: req)

        case ("POST", "/open"):
            return await handlePostOpen(req: req, model: model)

        default:
            return ("404 Not Found", encodeJSON(["error": "Unknown endpoint \(req.method) \(req.path)"]))
        }
    }

    // MARK: - Email Handlers

    private struct EmailSummaryDTO: Encodable {
        let key: String
        let account: String
        let threadID: String
        let subject: String
        let fromName: String
        let fromAddress: String
        let snippet: String
        let date: Date
        let unread: Bool
        let messageCount: Int
        let messageIDHeader: String?
        let folderHint: String?
    }

    private func handleGetEmails(req: HTTPRequest, model: AppModel) async -> (String, Data) {
        let q = (req.query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let folderPath = (req.query["folder"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let accountFilter = (req.query["account"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let limit = min(150, max(1, Int(req.query["limit"] ?? "60") ?? 60))

        var threads: [MailThread] = []

        if !folderPath.isEmpty {
            let matchingFolders = model.accounts.flatMap { acc -> [MailFolder] in
                if !accountFilter.isEmpty && acc.email != accountFilter { return [] }
                return (model.folders[acc.email] ?? MailFolder.system(for: acc.email)).filter {
                    $0.path.caseInsensitiveCompare(folderPath) == .orderedSame ||
                    $0.name.caseInsensitiveCompare(folderPath) == .orderedSame ||
                    $0.id == folderPath ||
                    ($0.labelID?.caseInsensitiveCompare(folderPath) == .orderedSame)
                }
            }
            for folder in matchingFolders {
                if let svc = model.mail(folder.account) {
                    if let fetched = try? await svc.threads(labelID: folder.labelID, query: q.isEmpty ? nil : q, max: limit) {
                        threads.append(contentsOf: fetched)
                    }
                }
            }
        } else {
            threads = model.inboxThreads + model.reminderThreads + model.setAsideThreads + model.sentThreads + model.folderThreads
            if !accountFilter.isEmpty {
                threads = threads.filter { $0.account == accountFilter }
            }
            if !q.isEmpty {
                let lower = q.lowercased()
                let localMatches = threads.filter {
                    $0.subject.lowercased().contains(lower) ||
                    $0.from.lowercased().contains(lower) ||
                    $0.fromAddress.lowercased().contains(lower) ||
                    $0.snippet.lowercased().contains(lower)
                }
                if localMatches.count >= 10 {
                    threads = localMatches
                } else {
                    var remote: [MailThread] = localMatches
                    for acc in model.accounts where accountFilter.isEmpty || acc.email == accountFilter {
                        if let svc = model.mail(acc.email),
                           let fetched = try? await svc.threads(labelID: nil, query: q, max: min(40, limit)) {
                            remote.append(contentsOf: fetched)
                        }
                    }
                    threads = remote
                }
            }
        }

        // Deduplicate & sort newest first
        var seen = Set<String>()
        var unique: [MailThread] = []
        for t in threads.sorted(by: { $0.date > $1.date }) {
            if seen.insert(t.id).inserted {
                unique.append(t)
            }
            if unique.count >= limit { break }
        }

        let dtos = unique.map { t in
            EmailSummaryDTO(
                key: t.id,
                account: t.account,
                threadID: t.threadID,
                subject: t.subject,
                fromName: t.from,
                fromAddress: t.fromAddress,
                snippet: t.snippet,
                date: t.date,
                unread: t.unread,
                messageCount: t.messageCount,
                messageIDHeader: t.messageID,
                folderHint: folderPath.isEmpty ? nil : folderPath
            )
        }
        return ("200 OK", encodeJSON(["emails": dtos]))
    }

    private func resolveConversationKeyAsync(key: String, messageID: String?, model: AppModel) async -> String {
        let all = model.inboxThreads + model.reminderThreads + model.setAsideThreads + model.sentThreads + model.folderThreads + (model.searchResults ?? [])
        if !key.isEmpty && all.contains(where: { $0.id == key }) {
            return key
        }
        let cleanedMid = messageID?
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>")))
            .lowercased() ?? ""
        if !cleanedMid.isEmpty {
            if let hit = all.first(where: {
                let candidate = $0.messageID?
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>")))
                    .lowercased()
                return candidate == cleanedMid
            }) {
                return hit.id
            }

            // Fallback lookup across accounts when the email moved folders or isn't in loaded lists
            let preferredAccount = key.split(separator: "|").first.map(String.init)
            let accountsToSearch: [String] = {
                if let pref = preferredAccount, !pref.isEmpty, model.account(pref) != nil {
                    return [pref]
                }
                return model.accounts.map(\.email)
            }()
            for acc in accountsToSearch {
                if model.account(acc)?.isIMAP == true {
                    return "\(acc)|\(cleanedMid)"
                }
                if let svc = model.mail(acc),
                   let found = try? await svc.threads(labelID: nil, query: "rfc822msgid:\(cleanedMid)", max: 3),
                   let first = found.first {
                    return first.id
                }
            }
        }
        return key
    }

    private func handleGetEmailSnapshot(req: HTTPRequest, model: AppModel) async -> (String, Data) {
        let rawKey = req.query["key"] ?? ""
        let msgID = req.query["messageID"]
        let resolvedKey = await resolveConversationKeyAsync(key: rawKey, messageID: msgID, model: model)
        guard !resolvedKey.isEmpty else {
            return ("400 Bad Request", encodeJSON(["error": "Missing key"]))
        }

        let msgs: [MailMessage]
        if let cached = model.messageCache[resolvedKey] ?? MessageCache.load(resolvedKey), !cached.isEmpty {
            msgs = cached
        } else if let fetched = await model.downloadMessagesFor(key: resolvedKey), !fetched.isEmpty {
            msgs = fetched
        } else {
            return ("404 Not Found", encodeJSON(["error": "Could not load messages for \(resolvedKey)"]))
        }

        struct SnapshotMsgDTO: Encodable {
            let id: String
            let from: String
            let to: String
            let cc: String
            let date: Date?
            let subject: String
            let textBody: String
            let htmlBody: String
            let attachmentNames: [String]
            let messageIDHeader: String?
        }
        struct SnapshotDTO: Encodable {
            let conversationKey: String
            let account: String
            let subject: String
            let capturedAt: Date
            let messages: [SnapshotMsgDTO]
        }

        let parts = resolvedKey.split(separator: "|").map(String.init)
        let account = parts.first ?? msgs.first?.account ?? ""
        let subject = msgs.first?.subject ?? "(No Subject)"
        let dto = SnapshotDTO(
            conversationKey: resolvedKey,
            account: account,
            subject: subject,
            capturedAt: Date(),
            messages: msgs.map { m in
                SnapshotMsgDTO(
                    id: m.id,
                    from: m.fromName.isEmpty ? m.from : "\(m.fromName) <\(m.from)>",
                    to: m.to,
                    cc: m.cc,
                    date: m.date,
                    subject: m.subject,
                    textBody: Self.stripHTML(m.html),
                    htmlBody: m.html,
                    attachmentNames: m.attachments.map(\.filename),
                    messageIDHeader: m.messageIDHeader.isEmpty ? nil : m.messageIDHeader
                )
            }
        )
        return ("200 OK", encodeJSON(dto))
    }

    private static func stripHTML(_ html: String) -> String {
        guard let data = html.data(using: .utf8),
              let attr = try? NSAttributedString(
                data: data,
                options: [.documentType: NSAttributedString.DocumentType.html, .characterEncoding: String.Encoding.utf8.rawValue],
                documentAttributes: nil
              ) else {
            return html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        }
        return attr.string.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - To-Do Handlers

    private struct SpawnedTodoDTO: Codable {
        let id: String
        var title: String
        var notes: String
        var priority: Int
        var dueDate: Date?
        var done: Bool
        var repeatRule: RepeatRule?
    }

    private struct TodoDTO: Codable {
        let id: String
        var title: String
        var notes: String
        var priority: Int
        var dueDate: Date?
        var done: Bool
        var conversationKey: String?
        var conversationTitle: String?
        var repeatRule: RepeatRule?
        var nextRepeatID: String?
        var spawnedNext: SpawnedTodoDTO?
    }

    private static func makeSpawnedTodoDTO(_ t: TodoItem) -> SpawnedTodoDTO {
        SpawnedTodoDTO(
            id: t.id,
            title: t.title,
            notes: t.notes,
            priority: t.priorityRaw,
            dueDate: t.dueDate,
            done: t.done,
            repeatRule: t.repeatRule
        )
    }

    private static func makeTodoDTO(_ t: TodoItem, spawnedNext: TodoItem? = nil) -> TodoDTO {
        TodoDTO(
            id: t.id,
            title: t.title,
            notes: t.notes,
            priority: t.priorityRaw,
            dueDate: t.dueDate,
            done: t.done,
            conversationKey: t.conversationKey,
            conversationTitle: t.conversationTitle.isEmpty ? nil : t.conversationTitle,
            repeatRule: t.repeatRule,
            nextRepeatID: t.nextRepeatID,
            spawnedNext: spawnedNext.map(makeSpawnedTodoDTO)
        )
    }

    private func handlePostTodo(req: HTTPRequest, model: AppModel) -> (String, Data) {
        struct TodoMutation: Decodable {
            let id: String?
            let title: String?
            let notes: String?
            let priority: Int?
            let dueDate: Date?
            let clearDueDate: Bool?
            let done: Bool?
            let repeatRule: RepeatRule?
            let clearRepeatRule: Bool?
        }

        guard let payload = try? makeDecoder().decode(TodoMutation.self, from: req.body) else {
            return ("400 Bad Request", encodeJSON(["error": "Invalid todo payload"]))
        }

        if let id = payload.id, let existing = model.todoStore.todos.first(where: { $0.id == id }) {
            if let title = payload.title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                existing.title = title
            }
            if let notes = payload.notes { existing.notes = notes }
            if let priority = payload.priority { existing.priorityRaw = max(0, min(2, priority)) }
            if payload.clearDueDate == true {
                existing.dueDate = nil
            } else if let due = payload.dueDate {
                existing.dueDate = due
            }
            if payload.clearRepeatRule == true {
                existing.repeatRule = nil
            } else if let rule = payload.repeatRule {
                var r = rule
                r.anchor = Calendar.current.startOfDay(for: existing.dueDate ?? r.anchor)
                existing.repeatRule = r
                if existing.dueDate == nil {
                    existing.dueDate = r.next(onOrAfter: Date()).flatMap {
                        Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: $0)
                    }
                }
            }
            if let done = payload.done, done != existing.done {
                model.toggleDone(existing, recordUndo: false)
            } else {
                model.save()
                model.scheduleTodo(existing)
            }
            let spawned = existing.nextRepeatID.flatMap { model.todo(id: $0) }
            return ("200 OK", encodeJSON(Self.makeTodoDTO(existing, spawnedNext: spawned)))
        }

        let newTitle = (payload.title ?? "New To-Do").trimmingCharacters(in: .whitespacesAndNewlines)
        let priority = Priority(rawValue: max(0, min(2, payload.priority ?? 1))) ?? .normal
        var initialDue = payload.dueDate
        var initialRule = payload.clearRepeatRule == true ? nil : payload.repeatRule
        if var r = initialRule {
            r.anchor = Calendar.current.startOfDay(for: initialDue ?? r.anchor)
            initialRule = r
            if initialDue == nil {
                initialDue = r.next(onOrAfter: Date()).flatMap {
                    Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: $0)
                }
            }
        }
        let created = model.addTodo(
            title: newTitle.isEmpty ? "New To-Do" : newTitle,
            notes: payload.notes ?? "",
            priority: priority,
            due: initialDue
        )
        if let initialRule {
            created.repeatRule = initialRule
            model.save()
            model.scheduleTodo(created)
        }
        if payload.done == true {
            model.toggleDone(created, recordUndo: false)
        }
        let spawned = created.nextRepeatID.flatMap { model.todo(id: $0) }
        return ("201 Created", encodeJSON(Self.makeTodoDTO(created, spawnedNext: spawned)))
    }

    // MARK: - Calendar Handler

    private func handleGetCalendar(model: AppModel) -> (String, Data) {
        struct CalEventDTO: Encodable {
            let id: String
            let eventID: String
            let seriesKey: String?
            let account: String
            let calendarID: String
            let calendarName: String
            let calendarColor: String
            let title: String
            let start: Date
            let end: Date
            let allDay: Bool
            let location: String
            let notes: String
        }
        let sorted = model.calendar.events.sorted { $0.start < $1.start }
        let dtos = sorted.prefix(250).map { ev in
            CalEventDTO(
                id: ev.id,
                eventID: ev.eventID,
                seriesKey: ev.seriesKey,
                account: ev.account,
                calendarID: ev.calendarID,
                calendarName: ev.calendarName,
                calendarColor: ev.calendarColor,
                title: ev.title,
                start: ev.start,
                end: ev.end,
                allDay: ev.allDay,
                location: ev.location,
                notes: ev.notes
            )
        }
        return ("200 OK", encodeJSON(["events": dtos]))
    }

    // MARK: - Link Handlers

    private func handlePostLink(req: HTTPRequest) -> (String, Data) {
        guard let link = try? makeDecoder().decode(PilotMapBackLink.self, from: req.body) else {
            return ("400 Bad Request", encodeJSON(["error": "Invalid link payload"]))
        }
        backLinks.removeAll { $0.id == link.id }
        backLinks.append(link)
        persistLinks()
        return ("200 OK", encodeJSON(["ok": true]))
    }

    private func handleDeleteLink(req: HTTPRequest) -> (String, Data) {
        let kind = req.query["kind"] ?? ""
        let targetID = req.query["targetID"] ?? ""
        let topicID = req.query["topicID"] ?? ""
        backLinks.removeAll { $0.kind == kind && $0.targetID == targetID && (topicID.isEmpty || $0.topicID == topicID) }
        persistLinks()
        return ("200 OK", encodeJSON(["ok": true]))
    }

    // MARK: - Open / Navigate Handler

    private func handlePostOpen(req: HTTPRequest, model: AppModel) async -> (String, Data) {
        struct OpenPayload: Decodable {
            let kind: String          // "email", "folder", "todos", "calendar"
            let key: String?
            let messageIDHeader: String?
            let title: String?
            let account: String?
            let folderPath: String?
        }
        guard let payload = try? makeDecoder().decode(OpenPayload.self, from: req.body) else {
            return ("400 Bad Request", encodeJSON(["error": "Invalid open payload"]))
        }

        NSApp.activate(ignoringOtherApps: true)
        if let mainWin = NSApp.windows.first(where: { $0.canBecomeMain }) {
            mainWin.makeKeyAndOrderFront(nil)
        }

        switch payload.kind {
        case "email":
            let key = await resolveConversationKeyAsync(key: payload.key ?? "", messageID: payload.messageIDHeader, model: model)
            if !key.isEmpty {
                requestedSidebar = .mail
                model.openConversation(key: key, title: payload.title ?? "")
            }
        case "folder":
            let acc = payload.account ?? ""
            let path = payload.folderPath ?? ""
            let candidates = (acc.isEmpty ? model.accounts.map(\.email) : [acc]).flatMap {
                model.folders[$0] ?? MailFolder.system(for: $0)
            }
            if let folder = candidates.first(where: {
                $0.path.caseInsensitiveCompare(path) == .orderedSame ||
                $0.name.caseInsensitiveCompare(path) == .orderedSame ||
                $0.id == path
            }) {
                requestedSidebar = .folder(folder.id)
                await model.openFolder(folder)
            } else {
                requestedSidebar = .mail
            }
        case "todos":
            requestedSidebar = .todos
        case "calendar":
            requestedSidebar = .calendar
        default:
            break
        }

        return ("200 OK", encodeJSON(["ok": true]))
    }
}
