import Foundation
import AuthenticationServices
import CryptoKit
import UIKit

enum AuthError: LocalizedError {
    case notConfigured, notSignedIn, cancelled, server(String)
    var errorDescription: String? {
        switch self {
        case .notConfigured: return "Google client ID is not set."
        case .notSignedIn: return "Not signed in."
        case .cancelled: return "Sign-in cancelled."
        case .server(let s): return s
        }
    }
}

/// Google OAuth 2.0 for an installed iOS app: PKCE + ASWebAuthenticationSession, tokens in the Keychain.
actor Auth {
    static let shared = Auth()

    static let scope = "openid email https://www.googleapis.com/auth/drive.readonly"
    static var clientID: String { Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String ?? "" }
    static var scheme: String { Bundle.main.object(forInfoDictionaryKey: "GoogleRedirectScheme") as? String ?? "" }
    static var redirectURI: String { scheme + ":/oauth2redirect" }
    static var isConfigured: Bool { !clientID.isEmpty && !clientID.contains("placeholder") }

    private var accessToken: String?
    private var expiry = Date.distantPast

    nonisolated var isSignedIn: Bool { Keychain.get("refresh_token") != nil }
    nonisolated var account: String { Keychain.get("account") ?? "" }

    // MARK: sign in

    @MainActor
    func signIn() async throws {
        guard Auth.isConfigured else { throw AuthError.notConfigured }
        let verifier = Self.randomURLSafe(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        var c = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        c.queryItems = [
            .init(name: "client_id", value: Auth.clientID),
            .init(name: "redirect_uri", value: Auth.redirectURI),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: Auth.scope),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256"),
            .init(name: "prompt", value: "consent"),
        ]
        let callback: URL = try await withCheckedThrowingContinuation { cont in
            let session = ASWebAuthenticationSession(url: c.url!, callbackURLScheme: Auth.scheme) { url, err in
                if let url { cont.resume(returning: url) }
                else if let e = err as? ASWebAuthenticationSessionError, e.code == .canceledLogin { cont.resume(throwing: AuthError.cancelled) }
                else { cont.resume(throwing: err ?? AuthError.cancelled) }
            }
            session.presentationContextProvider = PresentationAnchor.shared
            session.prefersEphemeralWebBrowserSession = false
            session.start()
        }
        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let e = items.first(where: { $0.name == "error" })?.value { throw AuthError.server(e) }
        guard let code = items.first(where: { $0.name == "code" })?.value else { throw AuthError.cancelled }
        let json = try await Auth.tokenRequest([
            "code": code, "client_id": Auth.clientID, "redirect_uri": Auth.redirectURI,
            "grant_type": "authorization_code", "code_verifier": verifier,
        ])
        guard let refresh = json["refresh_token"] as? String else { throw AuthError.server("No refresh token returned.") }
        Keychain.set(refresh, for: "refresh_token")
        if let idt = json["id_token"] as? String, let email = Self.email(fromIDToken: idt) { Keychain.set(email, for: "account") }
        await store(json)
    }

    func signOut() {
        if let rt = Keychain.get("refresh_token") {
            var r = URLRequest(url: URL(string: "https://oauth2.googleapis.com/revoke?token=\(rt)")!)
            r.httpMethod = "POST"
            URLSession.shared.dataTask(with: r).resume()
        }
        Keychain.delete("refresh_token"); Keychain.delete("account")
        accessToken = nil; expiry = .distantPast
    }

    // MARK: tokens

    func token() async throws -> String {
        if let t = accessToken, Date() < expiry.addingTimeInterval(-120) { return t }
        guard let rt = Keychain.get("refresh_token") else { throw AuthError.notSignedIn }
        let json = try await Auth.tokenRequest([
            "client_id": Auth.clientID, "refresh_token": rt, "grant_type": "refresh_token",
        ])
        store(json)
        guard let t = accessToken else { throw AuthError.server("No access token.") }
        return t
    }

    func invalidate() { expiry = .distantPast }

    private func store(_ json: [String: Any]) {
        if let t = json["access_token"] as? String {
            accessToken = t
            expiry = Date().addingTimeInterval(TimeInterval((json["expires_in"] as? Int) ?? 3600))
        }
    }

    private static func tokenRequest(_ form: [String: String]) async throws -> [String: Any] {
        var r = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = form.map { "\($0.key)=\($0.value.formEncoded)" }.joined(separator: "&").data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: r)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if (resp as? HTTPURLResponse)?.statusCode != 200 {
            let msg = (json["error_description"] as? String) ?? (json["error"] as? String) ?? "Token request failed."
            if (json["error"] as? String) == "invalid_grant" { Keychain.delete("refresh_token") }
            throw AuthError.server(msg)
        }
        return json
    }

    private static func randomURLSafe(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b).base64URL
    }

    private static func email(fromIDToken t: String) -> String? {
        let parts = t.split(separator: ".")
        guard parts.count > 1 else { return nil }
        var s = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.count % 4 != 0 { s += "=" }
        guard let d = Data(base64Encoded: s), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return j["email"] as? String
    }
}

final class PresentationAnchor: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = PresentationAnchor()
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first ?? ASPresentationAnchor()
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension String {
    var formEncoded: String {
        var allowed = CharacterSet.alphanumerics; allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}

enum Keychain {
    private static let service = "app.oursblanc.driveplayer"
    static func get(_ key: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func set(_ value: String, for key: String) {
        delete(key)
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key, kSecValueData as String: Data(value.utf8),
                                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock]
        SecItemAdd(q as CFDictionary, nil)
    }
    static func delete(_ key: String) {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: key]
        SecItemDelete(q as CFDictionary)
    }
}
