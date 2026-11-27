import Foundation
import AuthenticationServices
import CryptoKit
import UIKit

struct TokenResponse: Decodable {
    let access_token: String
    let expires_in: Int
    let refresh_token: String?
}

enum AuthError: LocalizedError {
    case cancelled, noCode, noRefreshToken, http(String)
    var errorDescription: String? {
        switch self {
        case .cancelled: return "Sign-in was cancelled."
        case .noCode: return "Google didn't return an authorization code."
        case .noRefreshToken: return "Google didn't return a refresh token. Remove the app at myaccount.google.com/permissions and try again."
        case .http(let s): return s
        }
    }
}

/// (iPhone) The same as the Mac's GoogleAuth.swift, except for the window the sign-in page opens over.
/// If you change one, change the other.
/// Handles Google sign-in (OAuth 2 with PKCE) and token refresh. No client secret needed.
@MainActor
final class GoogleAuth: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = GoogleAuth()
    private var session: ASWebAuthenticationSession?

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            // (iPhone) The window Pilot Mail is showing in.
            let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
            return scene.keyWindow ?? scene.windows.first ?? UIWindow(windowScene: scene)
        }
    }

    /// Config's permissions, plus (5.0) managing Gmail filters, for blocked and always-allowed senders.
    /// Added here rather than in Config.swift, so your Config.swift stays as it is.
    static let scopes: [String] = {
        let filters = "https://www.googleapis.com/auth/gmail.settings.basic"
        return Config.scopes.contains(filters) ? Config.scopes : Config.scopes + [filters]
    }()

    /// Opens Google's sign-in page and returns tokens for whichever account the user picks.
    func signIn() async throws -> TokenResponse {
        let verifier = Self.randomString()
        let challenge = Self.base64url(Data(SHA256.hash(data: Data(verifier.utf8))))

        var comps = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        comps.queryItems = [
            .init(name: "client_id", value: Config.googleClientID),
            .init(name: "redirect_uri", value: Config.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: Self.scopes.joined(separator: " ")),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "select_account consent")
        ]

        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let s = ASWebAuthenticationSession(url: comps.url!, callbackURLScheme: Config.redirectScheme) { url, error in
                if let url { cont.resume(returning: url) }
                else { cont.resume(throwing: error ?? AuthError.cancelled) }
            }
            s.presentationContextProvider = self
            // A normal (not private) window: Google's "unverified app" page needs cookies to continue.
            // "prompt=select_account" still lets you choose a different account each time.
            s.prefersEphemeralWebBrowserSession = false
            self.session = s
            s.start()
        }

        guard let code = URLComponents(url: callback, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "code" })?.value else { throw AuthError.noCode }

        let tokens = try await Self.tokenRequest([
            "client_id": Config.googleClientID,
            "code": code,
            "code_verifier": verifier,
            "redirect_uri": Config.redirectURI,
            "grant_type": "authorization_code"
        ])
        guard tokens.refresh_token != nil else { throw AuthError.noRefreshToken }
        return tokens
    }

    static func refresh(_ refreshToken: String) async throws -> TokenResponse {
        try await tokenRequest([
            "client_id": Config.googleClientID,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token"
        ])
    }

    private static func tokenRequest(_ params: [String: String]) async throws -> TokenResponse {
        var req = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body = URLComponents()
        body.queryItems = params.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = body.percentEncodedQuery?
            .replacingOccurrences(of: "+", with: "%2B")
            .data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw AuthError.http(String(data: data, encoding: .utf8) ?? "Token request failed")
        }
        return try JSONDecoder().decode(TokenResponse.self, from: data)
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
