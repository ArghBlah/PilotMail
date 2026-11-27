import Foundation
import AuthenticationServices
import CryptoKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - Where sync keeps its files (7.6)
//
// Two free choices, both your own storage:
// - Google Drive: a hidden app folder that only Pilot Mail can see (the "drive.appdata" permission, which can't
//   see any of your other files). It has its own sign-in, separate from your mail accounts, so nothing about
//   your mail sign-ins changes. Needs the Google Drive API turned on in your Google Cloud project (free).
// - Dropbox: an app folder, Dropbox/Apps/<your app's name>, using a free Dropbox app key you make once.
//   The key is kept in Pilot Mail's settings, not in Config.swift.
// (iPhone 3.0) Shared with the iPhone, which joins in as one more device with its own file.
// Each Mac writes one file of its own ("mac-<id>.json") and reads everyone else's, so two Macs never write
// over each other's file.

struct CloudFile: Hashable {
    let ref: String          // Drive: the file's id. Dropbox: its path.
    let name: String
    let tag: String          // changes whenever the file does
}

enum SyncService: String, CaseIterable {
    case off, google, dropbox
    var title: String {
        switch self {
        case .off: return "Off"
        case .google: return "Google Drive"
        case .dropbox: return "Dropbox"
        }
    }
}

enum SyncCloudError: LocalizedError {
    case notConnected, signedOut, http(Int, String), noCode, noAppKey
    var errorDescription: String? {
        switch self {
        case .notConnected: return "Not connected yet."
        case .signedOut: return "The connection has run out. Connect again below."
        case .http(let code, let text): return "The server said \(code): \(text)"
        case .noCode: return "No sign-in code came back."
        case .noAppKey: return "Paste your Dropbox app key first."
        }
    }
}

@MainActor
protocol SyncCloud {
    func list() async throws -> [CloudFile]
    func download(_ f: CloudFile) async throws -> Data
    func upload(name: String, data: Data, replacing: CloudFile?) async throws
    func delete(_ f: CloudFile) async throws
}

// MARK: - Sign-in (OAuth with PKCE, no secrets)

@MainActor
final class SyncAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = SyncAuth()
    static let googleKeychain = "sync.google"
    static let dropboxKeychain = "sync.dropbox"
    static let dropboxRedirect = "pilotmail-dropbox://auth"
    static let dropboxKeyDefault = "syncDropboxAppKey"

    private var session: ASWebAuthenticationSession?
    private var access: [String: (token: String, until: Date)] = [:]
    /// For "Connect with a code instead": the verifier waiting for the code you paste.
    private var waitingVerifier: String?

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            #if os(macOS)
            return NSApp.keyWindow ?? NSApp.windows.first ?? NSWindow()
            #else
            // (iPhone 3.0) The window Pilot Mail is showing in.
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
            return scene.keyWindow ?? scene.windows.first ?? UIWindow(windowScene: scene)
            #endif
        }
    }

    var dropboxAppKey: String {
        (UserDefaults.standard.string(forKey: Self.dropboxKeyDefault) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func isConnected(_ s: SyncService) -> Bool {
        switch s {
        case .off: return false
        case .google: return Keychain.load(Self.googleKeychain) != nil
        case .dropbox: return Keychain.load(Self.dropboxKeychain) != nil
        }
    }

    func disconnect(_ s: SyncService) {
        switch s {
        case .off: break
        case .google: Keychain.delete(Self.googleKeychain); access[Self.googleKeychain] = nil
        case .dropbox: Keychain.delete(Self.dropboxKeychain); access[Self.dropboxKeychain] = nil
        }
    }

    // Google

    func connectGoogle() async throws {
        let verifier = Self.randomString()
        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            .init(name: "client_id", value: Config.googleClientID),
            .init(name: "redirect_uri", value: Config.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: "https://www.googleapis.com/auth/drive.appdata"),
            .init(name: "code_challenge", value: Self.challenge(verifier)),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "select_account consent")
        ]
        let code = try await webSignIn(comps.url!, scheme: Config.redirectScheme)
        let tokens = try await Self.tokenRequest("https://oauth2.googleapis.com/token", [
            "client_id": Config.googleClientID, "code": code, "code_verifier": verifier,
            "redirect_uri": Config.redirectURI, "grant_type": "authorization_code"
        ])
        guard let refresh = tokens.refresh_token else { throw AuthError.noRefreshToken }
        Keychain.save(refresh, for: Self.googleKeychain)
        access[Self.googleKeychain] = (tokens.access_token, Date().addingTimeInterval(Double(tokens.expires_in) - 60))
    }

    // Dropbox

    private func dropboxAuthorizeURL(verifier: String, redirect: Bool) throws -> URL {
        guard !dropboxAppKey.isEmpty else { throw SyncCloudError.noAppKey }
        var comps = URLComponents(string: "https://www.dropbox.com/oauth2/authorize")!
        comps.queryItems = [
            .init(name: "client_id", value: dropboxAppKey),
            .init(name: "response_type", value: "code"),
            .init(name: "code_challenge", value: Self.challenge(verifier)),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "token_access_type", value: "offline")
        ]
        if redirect { comps.queryItems?.append(.init(name: "redirect_uri", value: Self.dropboxRedirect)) }
        return comps.url!
    }

    func connectDropbox() async throws {
        let verifier = Self.randomString()
        let url = try dropboxAuthorizeURL(verifier: verifier, redirect: true)
        let code = try await webSignIn(url, scheme: "pilotmail-dropbox")
        try await finishDropbox(code: code, verifier: verifier, redirect: true)
    }

    /// The backup way: Dropbox shows a code in your browser, and you paste it into Pilot Mail.
    func startDropboxCode() throws {
        let verifier = Self.randomString()
        waitingVerifier = verifier
        let url = try dropboxAuthorizeURL(verifier: verifier, redirect: false)
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    func finishDropboxCode(_ pasted: String) async throws {
        let code = pasted.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let verifier = waitingVerifier, !code.isEmpty else { throw SyncCloudError.noCode }
        try await finishDropbox(code: code, verifier: verifier, redirect: false)
        waitingVerifier = nil
    }

    private func finishDropbox(code: String, verifier: String, redirect: Bool) async throws {
        var params = ["client_id": dropboxAppKey, "code": code, "code_verifier": verifier, "grant_type": "authorization_code"]
        if redirect { params["redirect_uri"] = Self.dropboxRedirect }
        let tokens = try await Self.tokenRequest("https://api.dropboxapi.com/oauth2/token", params)
        guard let refresh = tokens.refresh_token else { throw AuthError.noRefreshToken }
        Keychain.save(refresh, for: Self.dropboxKeychain)
        access[Self.dropboxKeychain] = (tokens.access_token, Date().addingTimeInterval(Double(tokens.expires_in) - 60))
    }

    // Tokens

    /// A fresh access token, refreshing it when it's about to run out.
    func token(_ s: SyncService) async throws -> String {
        let slot = s == .google ? Self.googleKeychain : Self.dropboxKeychain
        if let a = access[slot], a.until > Date() { return a.token }
        guard let refresh = Keychain.load(slot) else { throw SyncCloudError.notConnected }
        let tokens: TokenResponse
        do {
            if s == .google {
                tokens = try await Self.tokenRequest("https://oauth2.googleapis.com/token",
                    ["client_id": Config.googleClientID, "refresh_token": refresh, "grant_type": "refresh_token"])
            } else {
                tokens = try await Self.tokenRequest("https://api.dropboxapi.com/oauth2/token",
                    ["client_id": dropboxAppKey, "refresh_token": refresh, "grant_type": "refresh_token"])
            }
        } catch AuthError.http(let text) where text.contains("invalid_grant") {
            throw SyncCloudError.signedOut
        }
        access[slot] = (tokens.access_token, Date().addingTimeInterval(Double(tokens.expires_in) - 60))
        return tokens.access_token
    }

    func forgetAccessToken(_ s: SyncService) {
        access[s == .google ? Self.googleKeychain : Self.dropboxKeychain] = nil
    }

    // Helpers

    private func webSignIn(_ url: URL, scheme: String) async throws -> String {
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { url, error in
                if let url { cont.resume(returning: url) } else { cont.resume(throwing: error ?? AuthError.cancelled) }
            }
            s.presentationContextProvider = self
            s.prefersEphemeralWebBrowserSession = false
            self.session = s
            s.start()
        }
        guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value else { throw SyncCloudError.noCode }
        return code
    }

    private static func tokenRequest(_ url: String, _ params: [String: String]) async throws -> TokenResponse {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = body.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw AuthError.http(String(data: data, encoding: .utf8) ?? "Sign-in failed")
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
    }

    private static func challenge(_ verifier: String) -> String {
        base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func randomString() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64url(Data(bytes))
    }

    private static func base64url(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Sends a request with the right token, and tries once more with a fresh token if it was turned down.
@MainActor
private func cloudRequest(_ service: SyncService, _ make: (String) -> URLRequest) async throws -> Data {
    for attempt in 0..<2 {
        let req = make(try await SyncAuth.shared.token(service))
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if (200..<300).contains(code) { return data }
        if code == 401 && attempt == 0 { SyncAuth.shared.forgetAccessToken(service); continue }
        let text = String(data: data, encoding: .utf8) ?? ""
        throw SyncCloudError.http(code, String(text.prefix(300)))
    }
    throw SyncCloudError.signedOut
}

// MARK: - Google Drive (hidden app folder)

@MainActor
struct GoogleDriveSync: SyncCloud {
    private struct ListReply: Decodable {
        struct F: Decodable { let id: String; let name: String; let md5Checksum: String?; let modifiedTime: String? }
        let files: [F]
        let nextPageToken: String?
    }

    func list() async throws -> [CloudFile] {
        var out: [CloudFile] = []
        var page: String?
        repeat {
            var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
            comps.queryItems = [
                .init(name: "spaces", value: "appDataFolder"),
                .init(name: "fields", value: "nextPageToken,files(id,name,md5Checksum,modifiedTime)"),
                .init(name: "pageSize", value: "100")
            ]
            if let page { comps.queryItems?.append(.init(name: "pageToken", value: page)) }
            let url = comps.url!
            let data = try await cloudRequest(.google) { token in
                var r = URLRequest(url: url)
                r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                return r
            }
            let reply = try JSONDecoder().decode(ListReply.self, from: data)
            out += reply.files.map { CloudFile(ref: $0.id, name: $0.name, tag: ($0.md5Checksum ?? "") + ($0.modifiedTime ?? "")) }
            page = reply.nextPageToken
        } while page != nil
        return out
    }

    func download(_ f: CloudFile) async throws -> Data {
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(f.ref)?alt=media")!
        return try await cloudRequest(.google) { token in
            var r = URLRequest(url: url)
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return r
        }
    }

    func upload(name: String, data: Data, replacing: CloudFile?) async throws {
        if let f = replacing {
            let url = URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(f.ref)?uploadType=media")!
            _ = try await cloudRequest(.google) { token in
                var r = URLRequest(url: url)
                r.httpMethod = "PATCH"
                r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                r.setValue("application/json", forHTTPHeaderField: "Content-Type")
                r.httpBody = data
                return r
            }
            return
        }
        let boundary = "pilot-\(UUID().uuidString)"
        let meta = try JSONSerialization.data(withJSONObject: ["name": name, "parents": ["appDataFolder"]])
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8))
        body.append(meta)
        body.append(Data("\r\n--\(boundary)\r\nContent-Type: application/json\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let url = URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart")!
        let payload = body
        _ = try await cloudRequest(.google) { token in
            var r = URLRequest(url: url)
            r.httpMethod = "POST"
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            r.setValue("multipart/related; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            r.httpBody = payload
            return r
        }
    }

    func delete(_ f: CloudFile) async throws {
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(f.ref)")!
        _ = try await cloudRequest(.google) { token in
            var r = URLRequest(url: url)
            r.httpMethod = "DELETE"
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return r
        }
    }

    /// Which Google account the files are in, for Settings.
    static func whoAmI() async -> String? {
        struct About: Decodable { struct U: Decodable { let emailAddress: String? }; let user: U }
        let url = URL(string: "https://www.googleapis.com/drive/v3/about?fields=user(emailAddress)")!
        guard let data = try? await cloudRequest(.google, { token in
            var r = URLRequest(url: url)
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            return r
        }) else { return nil }
        return (try? JSONDecoder().decode(About.self, from: data))?.user.emailAddress
    }
}

// MARK: - Dropbox (app folder)

@MainActor
struct DropboxSync: SyncCloud {
    private struct ListReply: Decodable {
        struct E: Decodable {
            let tag: String; let name: String; let path_lower: String?; let rev: String?
            enum CodingKeys: String, CodingKey { case tag = ".tag", name, path_lower, rev }
        }
        let entries: [E]
        let cursor: String
        let has_more: Bool
    }

    private static func argHeader(_ dict: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: dict)) ?? Data()
        // The header has to be plain ASCII.
        return String(data: data, encoding: .utf8)!.unicodeScalars.map {
            $0.isASCII ? String($0) : String(format: "\\u%04x", $0.value)
        }.joined()
    }

    private func rpc(_ endpoint: String, _ body: [String: Any]) async throws -> Data {
        let url = URL(string: "https://api.dropboxapi.com/2/\(endpoint)")!
        let payload = try JSONSerialization.data(withJSONObject: body)
        return try await cloudRequest(.dropbox) { token in
            var r = URLRequest(url: url)
            r.httpMethod = "POST"
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = payload
            return r
        }
    }

    func list() async throws -> [CloudFile] {
        var out: [CloudFile] = []
        var reply = try JSONDecoder().decode(ListReply.self, from: try await rpc("files/list_folder", ["path": ""]))
        while true {
            out += reply.entries.filter { $0.tag == "file" }
                .map { CloudFile(ref: $0.path_lower ?? "/\($0.name.lowercased())", name: $0.name, tag: $0.rev ?? "") }
            guard reply.has_more else { break }
            reply = try JSONDecoder().decode(ListReply.self, from: try await rpc("files/list_folder/continue", ["cursor": reply.cursor]))
        }
        return out
    }

    func download(_ f: CloudFile) async throws -> Data {
        let url = URL(string: "https://content.dropboxapi.com/2/files/download")!
        let arg = Self.argHeader(["path": f.ref])
        return try await cloudRequest(.dropbox) { token in
            var r = URLRequest(url: url)
            r.httpMethod = "POST"
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            r.setValue(arg, forHTTPHeaderField: "Dropbox-API-Arg")
            return r
        }
    }

    func upload(name: String, data: Data, replacing: CloudFile?) async throws {
        let url = URL(string: "https://content.dropboxapi.com/2/files/upload")!
        let arg = Self.argHeader(["path": "/\(name)", "mode": "overwrite", "mute": true])
        _ = try await cloudRequest(.dropbox) { token in
            var r = URLRequest(url: url)
            r.httpMethod = "POST"
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            r.setValue(arg, forHTTPHeaderField: "Dropbox-API-Arg")
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            r.httpBody = data
            return r
        }
    }

    func delete(_ f: CloudFile) async throws {
        _ = try await rpc("files/delete_v2", ["path": f.ref])
    }

    /// Which Dropbox account the files are in, for Settings.
    static func whoAmI() async -> String? {
        struct Account: Decodable { let email: String? }
        let url = URL(string: "https://api.dropboxapi.com/2/users/get_current_account")!
        guard let data = try? await cloudRequest(.dropbox, { token in
            var r = URLRequest(url: url)
            r.httpMethod = "POST"
            r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
            r.httpBody = Data("null".utf8)
            return r
        }) else { return nil }
        return (try? JSONDecoder().decode(Account.self, from: data))?.email
    }
}
