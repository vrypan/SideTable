import Foundation
import ApronCore

/// External sign-in's native redirect (§4.12.2). The scheme contains a `.`,
/// as servers require of a private-use scheme (RFC 8252 §7.1), and the
/// browser returns `?code=…&state=…` or `?error=…&state=…` to it.
enum BrowserSignIn {
    static let clientID = "chat.sidetable.mac"
    static let redirectURI = "chat.sidetable.mac:/signed-in"
    static let lifetime: TimeInterval = 10 * 60

    /// One sign-in page that this app opened. The state and the PKCE verifier
    /// never leave the app except in the redemption on the server's connection.
    struct Attempt {
        let state = UUID().uuidString + UUID().uuidString
        let pkce = ExternalSignIn.PKCE.random()
        let expiresAt: Date
        init(now: Date = Date()) { expiresAt = now.addingTimeInterval(BrowserSignIn.lifetime) }
        func matches(_ callback: Callback, now: Date = Date()) -> Bool {
            now < expiresAt && callback.state == state
        }
    }

    struct Callback: Equatable {
        enum Outcome: Equatable { case code(String), declined, failed(String) }
        let state: String
        let outcome: Outcome
    }

    static func isCallback(_ url: URL) -> Bool {
        url.scheme?.lowercased() == clientID
    }

    static func parse(_ url: URL) -> Callback? {
        guard isCallback(url), url.absoluteString.utf8.count <= 16 * 1024,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.host == nil, parts.user == nil, parts.password == nil, parts.port == nil,
              parts.path == "/signed-in", parts.fragment == nil, let items = parts.queryItems else { return nil }
        var values: [String: String] = [:]
        for item in items where ["state", "code", "error"].contains(item.name) {
            guard values[item.name] == nil, let value = item.value, !value.isEmpty else { return nil }
            values[item.name] = value
        }
        guard let state = values["state"], state.utf8.count <= 256 else { return nil }
        if let error = values["error"] {
            // Show only a bounded OAuth error code, never other page-supplied text.
            let code = String(String.UnicodeScalarView(error.unicodeScalars.prefix { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "_") }.prefix(64)))
            return Callback(state: state, outcome: error == "access_denied" ? .declined : .failed(code.isEmpty ? "unknown" : code))
        }
        guard let code = values["code"], code.utf8.count <= 4096,
              !code.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else { return nil }
        // A matching state selects the original connection; `iss` is not needed
        // because the code is redeemed on that connection (§4.12.1).
        return Callback(state: state, outcome: .code(code))
    }
}
