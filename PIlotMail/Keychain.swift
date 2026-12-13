import Foundation
import Security

/// Stores each account's refresh token in the macOS/iOS Keychain.
enum Keychain {
    private static let service = "PilotMail.google"
    private static let errorLock = NSLock()
    nonisolated(unsafe) private static var _lastError: String?

    /// Most recent Keychain error message, if any (surfaced in Settings → Accounts).
    static var lastError: String? {
        errorLock.withLock { _lastError }
    }

    static func clearError() {
        errorLock.withLock { _lastError = nil }
    }

    /// Returns false if the Keychain wouldn't take it (rare: a locked or damaged Keychain). (8.3)
    @discardableResult
    static func save(_ value: String, for account: String) -> Bool {
        let data = Data(value.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        // (8.3) Readable once the Mac (or iPhone) has been unlocked after starting up, so mail can check in the
        // background. (Not "this device only", so Migration Assistant still brings it to a new Mac.)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(add as CFDictionary, nil)
        if status == errSecSuccess {
            errorLock.withLock { _lastError = nil }
            return true
        }
        let reason = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
        errorLock.withLock { _lastError = "Couldn't save credentials for \(account) in Keychain (\(reason))." }
        return false
    }

    static func load(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
