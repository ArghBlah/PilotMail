import Foundation
import SwiftUI

/// One connected account: Google (Workspace or personal Gmail), or IMAP (e.g. iCloud Mail).
struct Account: Codable, Identifiable, Hashable {
    var id: String { email }
    let email: String
    var colorHex: String        // used to color-code which account an item belongs to
    var includeInUnified: Bool  // toggled from the sidebar filter
    var downloadDays: Int?      // keep this much mail on this Mac: nil = just what you open, 0 = everything, else days
    var imap: IMAPSettings?     // nil = Google account

    var isIMAP: Bool { imap != nil }
    /// Where "Open in web" goes. (8.6) A web address that isn't valid (a typo, a space) falls back to the
    /// provider's usual page instead of crashing the app.
    var webMailURL: URL {
        let fallback = URL(string: imap == nil ? "https://mail.google.com/mail/" : "https://www.icloud.com/mail") ?? URL(fileURLWithPath: "/")
        if imap == nil {
            let who = email.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            return URL(string: "https://mail.google.com/mail/?authuser=\(who)") ?? fallback
        }
        let typed = (imap?.webURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return fallback }
        let full = typed.contains("://") ? typed : "https://" + typed
        guard let url = URL(string: full), url.host != nil else { return fallback }
        return url
    }
}

/// Server details for an IMAP account. The password lives in the Keychain, not here.
struct IMAPSettings: Codable, Hashable, Sendable {
    var provider: String = "iCloud"
    var imapHost = "imap.mail.me.com"
    var imapPort = 993            // always TLS
    var smtpHost = "smtp.mail.me.com"
    var smtpPort = 587            // 587 = STARTTLS, 465 = TLS from the start
    var username = ""             // blank = try the name before the @, then the full address
    var webURL: String? = "https://www.icloud.com/mail"

    static let iCloud = IMAPSettings()

    /// The Keychain entry for this account's app-specific password.
    static func keychainKey(_ email: String) -> String { "imap:\(email)" }
}

enum APIError: LocalizedError {
    case notSignedIn(String), http(Int, String)
    var errorDescription: String? {
        switch self {
        case .notSignedIn(let e): return "\(e) needs to sign in again."
        case .http(let code, let body): return "Google returned \(code): \(body.prefix(300))"
        }
    }
}

/// Makes authorized calls to Google APIs on behalf of one account, refreshing tokens as needed.
actor GoogleClient {
    let email: String
    private var accessToken: String?
    private var expiry = Date.distantPast

    init(email: String, accessToken: String? = nil, expiresIn: Int = 0) {
        self.email = email
        self.accessToken = accessToken
        if accessToken != nil { expiry = Date().addingTimeInterval(TimeInterval(expiresIn - 60)) }
    }

    /// (8.3, simplified in 8.5.1) A refresh already on its way: everything that asks meanwhile waits for it to
    /// finish and then uses the new sign-in, instead of each asking Google at once. 8.3 shared one Task between
    /// all the askers, which crashed a search in Swift's own task code; a plain "wait and look again" can't.
    private var isRefreshing = false

    private func token() async throws -> String {
        if let accessToken, Date() < expiry { return accessToken }
        if isRefreshing {
            // Up to 30 seconds, looking every tenth of a second. Google usually answers in well under one.
            for _ in 0..<300 {
                try await Task.sleep(for: .milliseconds(100))
                if !isRefreshing { break }
            }
            if let accessToken, Date() < expiry { return accessToken }
            // The other refresh failed or took too long: try once ourselves, below.
        }
        guard let refresh = Keychain.load(email) else { throw APIError.notSignedIn(email) }
        isRefreshing = true
        defer { isRefreshing = false }
        let t = try await GoogleAuth.refresh(refresh)
        accessToken = t.access_token
        expiry = Date().addingTimeInterval(TimeInterval(t.expires_in - 60))
        return t.access_token
    }

    /// `query` is a list of pairs so a parameter can repeat (e.g. metadataHeaders).
    func request(_ method: String = "GET", _ url: String, query: [(String, String)] = [], body: Data? = nil) async throws -> Data {
        var comps = URLComponents(string: url)!
        if !query.isEmpty { comps.queryItems = query.map { URLQueryItem(name: $0.0, value: $0.1) } }
        var req = URLRequest(url: comps.url!)
        req.httpMethod = method
        req.setValue("Bearer \(try await token())", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            throw APIError.http(code, String(data: data, encoding: .utf8) ?? "")
        }
        return data
    }

    func get<T: Decodable & Sendable>(_ type: T.Type, _ url: String, query: [(String, String)] = []) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await request("GET", url, query: query))
    }

    func send<B: Encodable & Sendable, T: Decodable & Sendable>(_ method: String, _ url: String, body: B, returning: T.Type) async throws -> T {
        let data = try await request(method, url, body: try JSONEncoder().encode(body))
        return try JSONDecoder().decode(T.self, from: data)
    }
}

/// For responses we don't need to read.
struct Empty: Codable {}

extension Color {
    init(hex: String) {
        var v: UInt64 = 0
        Scanner(string: hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))).scanHexInt64(&v)
        self.init(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }
}

/// Palette used for accounts and for user color-coding.
let pilotPalette = ["#E4572E", "#2E86AB", "#3BB273", "#F3A712", "#7768AE", "#D1495B", "#00A6A6", "#6C757D"]
