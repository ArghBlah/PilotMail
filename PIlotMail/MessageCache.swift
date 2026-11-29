import Foundation

/// Keeps a copy of each conversation's messages on this Mac, so emails open instantly.
/// A conversation is re-downloaded only when Gmail says it has a different number of messages.
/// Stored in the app's own private folder; old copies are cleaned up automatically.
enum MessageCache {
    private static let maxFiles = 3000
    private static let maxAge: TimeInterval = 60 * 60 * 24 * 90   // 90 days since last opened

    private static let folder: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("PilotMail/MessageCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    private static func safeName(_ key: String) -> String {
        key.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined()
    }

    private static func file(_ key: String) -> URL {
        folder.appendingPathComponent(safeName(key) + ".json")
    }

    /// Saving happens in order on one background queue, so the screen never waits for the disk.
    private static let writer = DispatchQueue(label: "PilotMail.messageCache", qos: .utility)

    static func load(_ key: String) -> [MailMessage]? {
        writer.sync {}                       // a save still in progress finishes first
        let url = file(key)
        guard let data = try? Data(contentsOf: url) else { return nil }
        // Touch it, so conversations you open often aren't cleaned up.
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return try? JSONDecoder().decode([MailMessage].self, from: data)
    }

    static func save(_ key: String, _ messages: [MailMessage]) {
        let url = file(key)
        writer.async {
            var copy = messages
            for i in copy.indices { copy[i].inlineData = [:] }   // images are fetched again when needed
            guard let data = try? JSONEncoder().encode(copy) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    static func remove(_ key: String) {
        let url = file(key)
        writer.async { try? FileManager.default.removeItem(at: url) }
    }

    /// (8.6) Deletes every saved conversation of an account (it was removed from Pilot Mail).
    /// Saved names start with the account's address, made file-safe, then the conversation.
    /// `keeping`: the other accounts, so one whose address starts the same way keeps its mail.
    static func removeAccount(_ email: String, keeping others: [String]) {
        let prefix = safeName("\(email)|")
        let spared = others.map { safeName("\($0)|") }.filter { $0.count > prefix.count && $0.hasPrefix(prefix) }
        writer.async {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            for f in files where f.lastPathComponent.hasPrefix(prefix) && !spared.contains(where: { f.lastPathComponent.hasPrefix($0) }) {
                try? FileManager.default.removeItem(at: f)
            }
        }
    }

    /// How much space the cache uses, for Settings.
    static func sizeDescription() -> String {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        let bytes = files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
        return "\(files.count) conversations, \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"
    }

    static func clearAll() {
        writer.sync {}
        LaunchCache.clear()
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for f in files { try? FileManager.default.removeItem(at: f) }
    }

    static func exists(_ key: String) -> Bool {
        writer.sync {}
        return FileManager.default.fileExists(atPath: file(key).path)
    }

    /// Deletes copies not opened in 90 days, and the oldest ones if there are too many.
    /// If you've chosen to download mail for an account (Settings → Accounts), nothing is pruned,
    /// so the range you asked for stays on this Mac.
    static func prune(keepDownloads: Bool = false) {
        if keepDownloads, UserDefaults.standard.bool(forKey: "hasMailDownloads") { return }
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []
        let dated = files.map { url in (url, (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast) }
            .sorted { $0.1 > $1.1 }
        for (i, item) in dated.enumerated() where i >= maxFiles || Date().timeIntervalSince(item.1) > maxAge {
            try? FileManager.default.removeItem(at: item.0)
        }
    }
}
