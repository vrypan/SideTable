import Foundation
import CryptoKit

public enum JSONValue: Codable, Sendable, Equatable, Hashable {
    case null, bool(Bool), number(Double), string(String), array([JSONValue]), object([String: JSONValue])

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        // Each mismatched attempt throws, so try the most common shapes first.
        // JSON types never overlap, and any valid JSON decodes as one of them.
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .object(let v): try c.encode(v)
        }
    }
    public var string: String? { if case .string(let v) = self { v } else { nil } }
    public var object: JSONObject? { if case .object(let v) = self { v } else { nil } }
    public var array: [JSONValue] { if case .array(let v) = self { v } else { [] } }
    public var bool: Bool? { if case .bool(let v) = self { v } else { nil } }
    public var number: Double? { if case .number(let v) = self { v } else { nil } }
}

public typealias JSONObject = [String: JSONValue]

extension Dictionary where Key == String, Value == JSONValue {
    /// User notifications replace ordinary fields, but patch extension keys individually.
    func mergingUserPatch(_ patch: JSONObject) -> JSONObject {
        var result = merging(patch) { _, new in new }
        if let ext = patch["ext"]?.object {
            result["ext"] = .object(object("ext").merging(ext) { _, new in new })
        }
        return result
    }
    public func string(_ key: String) -> String? { self[key]?.string }
    public func object(_ key: String) -> JSONObject { self[key]?.object ?? [:] }
    public func objects(_ key: String) -> [JSONObject] { self[key]?.array.compactMap(\.object) ?? [] }
    public func strings(_ key: String) -> [String] { self[key]?.array.compactMap(\.string) ?? [] }
    public func bool(_ key: String) -> Bool { self[key]?.bool == true }
    public func logID(_ key: String) -> UInt64? { string(key).flatMap(LogID.init)?.value }
    public var messageIdentity: String { string("message_id") ?? "" }
}

public struct LogID: Sendable, Equatable, Comparable {
    public let value: UInt64
    public init?(_ string: String) {
        guard !string.isEmpty, string.first != "0", string.utf8.allSatisfy({ (48...57).contains($0) }),
              let number = UInt64(string), number > 0, number < 9_007_199_254_740_992 else { return nil }
        value = number
    }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.value < rhs.value }
}

public struct WireFrame: Codable, Sendable, Equatable {
    public var method: String?
    public var id: String?
    public var params: JSONObject?
    public var result: JSONObject?
    public var error: RPCError?
    public init(method: String? = nil, id: String? = nil, params: JSONObject? = nil, result: JSONObject? = nil, error: RPCError? = nil) {
        self.method = method; self.id = id; self.params = params; self.result = result; self.error = error
    }
}

public struct RPCError: Codable, Error, Sendable, Equatable, LocalizedError {
    public var code: Int
    public var message: String
    public var data: JSONValue?
    public init(code: Int, message: String, data: JSONValue? = nil) { self.code = code; self.message = message; self.data = data }
    public var errorDescription: String? { message }
    public var retryAfter: Double? { data?.object?["retry_after"]?.number }
}

public enum ClientError: Error, LocalizedError, Sendable {
    case invalidURL, disconnected, timeout, unsupportedVersion, invalidHistory, notReady, insecureURL, invalidSignInURL, invalidSignInProposal
    public var errorDescription: String? {
        switch self {
        case .invalidURL: "Enter a valid server hostname or WebSocket URL."
        case .disconnected: "The connection closed. Delivery may be uncertain."
        case .timeout: "The server did not reply. Delivery may be uncertain."
        case .unsupportedVersion: "The server did not announce a valid Apron protocol version."
        case .invalidSignInProposal: "The browser sign-in could not be prepared for this server address."
        case .invalidSignInURL: "The server returned an invalid sign-in URL. Use HTTPS, or HTTP on localhost."
        case .invalidHistory: "The server returned inconsistent history. Please reconnect."
        case .notReady: "Wait until the conversation finishes connecting."
        case .insecureURL: "Use wss:// for remote servers. Unencrypted connections are limited to localhost."
        }
    }
}

public enum ServerAddress {
    public static func normalize(_ input: String) throws -> URL {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, var c = URLComponents(string: text.contains("://") ? text : "wss://" + text),
              let host = c.host, !host.isEmpty, c.user == nil, c.password == nil, c.fragment == nil,
              let scheme = c.scheme?.lowercased(), ["ws", "wss"].contains(scheme) else { throw ClientError.invalidURL }
        if scheme == "ws" && !["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased()) { throw ClientError.insecureURL }
        c.scheme = scheme; c.host = host.lowercased()
        if (scheme == "wss" && c.port == 443) || (scheme == "ws" && c.port == 80) { c.port = nil }
        c.percentEncodedPath = removeDotSegments(normalizeEscapes(c.percentEncodedPath))
        if c.path.isEmpty { c.path = "/" }
        c.percentEncodedQuery = c.percentEncodedQuery.map(normalizeEscapes)
        guard let url = c.url else { throw ClientError.invalidURL }
        return url
    }
    private static func normalizeEscapes(_ text: String) -> String {
        let bytes = Array(text.utf8)
        var result = "", i = 0
        while i < bytes.count {
            if bytes[i] == 37, i + 2 < bytes.count,
               let byte = UInt8(String(decoding: bytes[(i + 1)...(i + 2)], as: UTF8.self), radix: 16) {
                if (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) || [45, 46, 95, 126].contains(byte) {
                    result.append(Character(UnicodeScalar(byte)))
                } else { result += String(format: "%%%02X", byte) }
                i += 3
            } else { result.append(Character(UnicodeScalar(bytes[i]))); i += 1 }
        }
        return result
    }
    private static func removeDotSegments(_ path: String) -> String {
        var input = path, output = ""
        while !input.isEmpty {
            if input.hasPrefix("../") { input.removeFirst(3) }
            else if input.hasPrefix("./") { input.removeFirst(2) }
            else if input.hasPrefix("/./") { input.removeFirst(2) }
            else if input == "/." { input = "/" }
            else if input.hasPrefix("/../") || input == "/.." {
                input = input == "/.." ? "/" : String(input.dropFirst(3))
                if let slash = output.lastIndex(of: "/") { output = String(output[..<slash]) } else { output = "" }
            } else if input == "." || input == ".." { input = "" }
            else {
                let start = input.hasPrefix("/") ? input.index(after: input.startIndex) : input.startIndex
                let end = input[start...].firstIndex(of: "/") ?? input.endIndex
                output += input[..<end]; input = String(input[end...])
            }
        }
        return output
    }
}

/// Reviewed versions determine warnings, not whether a connection may proceed.
public enum ApronProtocol {
    public static func validVersion(_ value: JSONValue?) -> Double? {
        guard let version = value?.number, version.isFinite, version > 0 else { return nil }
        return version
    }

    public static func compatibilityWarning(_ value: JSONValue?) -> String? {
        guard let version = validVersion(value), !supports(value) else { return nil }
        let label = version.formatted(.number.grouping(.never))
        return "SideTable supports Apron protocol versions 8–11, but this server uses version \(label). SideTable will continue connecting, but some features may not work as expected."
    }

    public static func supports(_ version: JSONValue?) -> Bool {
        version == .number(8) || version == .number(9) || version == .number(10) || version == .number(11)
    }
}

/// `server.labels` (§3.2): the server's short plain-text name for each scheme,
/// such as "Acme SSO", which fits on one button.
public enum SignInLabels {
    public static func label(_ scheme: String, server: JSONObject) -> String? {
        clean(server.object("labels").string(scheme))
    }

    /// Single-line, bounded text; nil when nothing is left.
    static func clean(_ value: String?) -> String? {
        guard let value else { return nil }
        let line = value.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ? " " : String($0) }.joined()
            .split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        guard !line.isEmpty else { return nil }
        return line.count > 40 ? String(line.prefix(39)) + "…" : line
    }
}

/// A passkey ceremony's action (§4.10): `register` creates a passkey, and
/// `login` signs in with one.
public enum PasskeyAction: String, Sendable { case login, register }

/// External sign-in (§4.12): the OAuth 2.1 authorization code grant with PKCE.
public enum ExternalSignIn {
    /// The OAuth profile arrived in v10; v9 used proposals with `return_url`.
    public static func supports(_ version: JSONValue?) -> Bool {
        (ApronProtocol.validVersion(version) ?? 0) >= 10
    }

    /// Only an absolute https URL, or http on a loopback host (§4.12.1).
    public static func url(_ value: String) throws -> URL {
        guard let parts = URLComponents(string: value), let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil,
              let scheme = parts.scheme?.lowercased(),
              scheme == "https" || (scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host.lowercased())),
              let url = parts.url else { throw ClientError.invalidSignInURL }
        return url
    }

    /// One way that external sign-in can go (`ext:auth_external`), such as "GitHub".
    public struct Option: Sendable, Equatable, Identifiable {
        public let id: String
        public let label: String
        public init(id: String, label: String) { self.id = id; self.label = label }
    }

    /// The options of `ext:auth_external`, while the server frame lists the
    /// capability. Servers send two or more; fewer means one `external` choice.
    /// Entries of the wrong type, or with an empty or over-long id, are skipped.
    public static func options(_ server: JSONObject) -> [Option] {
        guard server.strings("capabilities").contains("ext:auth_external") else { return [] }
        var seen = Set<String>()
        let options = (server.object("ext").object("auth_external")["options"]?.array ?? []).compactMap { value -> Option? in
            guard let entry = value.object, let id = entry.string("id"), !id.isEmpty, id.utf8.count <= 64,
                  let label = SignInLabels.clean(entry.string("label")), seen.insert(id).inserted else { return nil }
            return Option(id: id, label: label)
        }
        return options.count >= 2 ? options : []
    }

    /// A begin result's `external`: the sign-in page, and its authorization server.
    public struct Begin: Sendable, Equatable {
        public let url: URL
        public let issuer: String?
        public init(url: URL, issuer: String? = nil) { self.url = url; self.issuer = issuer }
        public init(_ result: JSONObject) throws {
            let external = result.object("external")
            try self.init(url: ExternalSignIn.url(external.string("url") ?? ""), issuer: external.string("issuer"))
        }
    }

    public struct PKCE: Sendable, Equatable {
        public let verifier: String
        public var challenge: String { ExternalSignIn.base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }
        public init(verifier: String) { self.verifier = verifier }
        /// 32 random bytes: a 43-character verifier (RFC 7636 §4.1).
        public static func random() -> PKCE {
            var generator = SystemRandomNumberGenerator()
            return PKCE(verifier: ExternalSignIn.base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })))
        }
    }

    /// The server's origin, which clients send as `resource` (§4.12.1):
    /// `https://` plus the address's host and port, or `http://` for `ws://`.
    /// Always derived from the address the client connected to.
    public static func origin(of address: URL) -> String? {
        guard let parts = URLComponents(url: address, resolvingAgainstBaseURL: false),
              let host = parts.percentEncodedHost, !host.isEmpty,
              let scheme = parts.scheme?.lowercased(), ["ws", "wss"].contains(scheme) else { return nil }
        let secure = scheme == "wss"
        var origin = (secure ? "https://" : "http://") + host.lowercased()
        if let port = parts.port, port != (secure ? 443 : 80) { origin += ":\(port)" }
        return origin
    }

    /// The sign-in page with the client's parameters added (§4.12.2). The
    /// page's own query is kept byte for byte, except a parameter that this
    /// client sets, which the server never sends.
    public static func authorizationURL(_ page: URL, clientID: String, redirectURI: String, pkce: PKCE,
                                        state: String, resource: String) -> URL? {
        guard var parts = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return nil }
        let ours: KeyValuePairs = ["response_type": "code", "client_id": clientID, "redirect_uri": redirectURI,
                                   "code_challenge": pkce.challenge, "code_challenge_method": "S256",
                                   "state": state, "resource": resource]
        let names = Set(ours.map(\.key))
        var pieces = (parts.percentEncodedQuery ?? "").split(separator: "&").map(String.init).filter { piece in
            let name = piece.split(separator: "=", maxSplits: 1).first.map(String.init) ?? ""
            return !names.contains(name.removingPercentEncoding ?? name)
        }
        pieces += ours.map { encode($0.key) + "=" + encode($0.value) }
        parts.percentEncodedQuery = pieces.joined(separator: "&")
        return parts.url
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
    private static func encode(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }
}

public enum MessageMentions {
    private static let version8 = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])@([A-Za-z0-9_.-]*[A-Za-z0-9_])"#)
    private static let version9 = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])@([A-Za-z0-9_](?:[A-Za-z0-9_.+@:-]*[A-Za-z0-9_])?)"#)
    private static let roles = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])@&([A-Za-z0-9_](?:[A-Za-z0-9_.+@:-]*[A-Za-z0-9_])?)"#)
    /// Appendix A.3: match the complete ID, never a known user's prefix.
    public static func userIDs(in text: String, version: Double = 10, members: [JSONObject] = []) -> Set<String> {
        let expression = version == 8 ? version8 : version9
        var result = Set(expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range(at: 1), in: text).map { String(text[$0]) }
        })
        if version >= 10 {
            let mentionedRoles = Set(roles.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
                Range($0.range(at: 1), in: text).map { String(text[$0]) }
            })
            for member in members where !mentionedRoles.isDisjoint(with: member.strings("roles")) {
                if let id = member.string("user_id") { result.insert(id) }
            }
        }
        return result
    }
}

/// A room-list cooldown is independent of message delivery and history requests.
public struct RoomListingLimited: Error, LocalizedError, Sendable {
    public let retryAt: Date
    public var errorDescription: String? {
        let seconds = max(1, ceil(retryAt.timeIntervalSinceNow))
        return "The server paused room and member refreshes. Try again in \(seconds.formatted(.number.precision(.fractionLength(0)))) seconds."
    }
}

/// Presentation helpers never change stored protocol strings or identifiers.
public enum UserText {
    public static func clean(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter { !(0x202A...0x202E).contains($0.value) }))
    }
    public static func isolated(_ text: String) -> String {
        // Strip unmatched isolation controls too, so content cannot escape our isolate.
        let safe = String(String.UnicodeScalarView(clean(text).unicodeScalars.filter { !(0x2066...0x2069).contains($0.value) }))
        return "\u{2068}" + safe + "\u{2069}"
    }
}

public enum ReactionEntry {
    public static func key(_ value: String) -> String { value.replacingOccurrences(of: "\u{FE0F}", with: "") }
    public static func isEmoji(_ value: String) -> Bool {
        guard value.count == 1 else { return false }
        let scalars = value.unicodeScalars
        return scalars.contains { $0.properties.isEmojiPresentation }
            || scalars.contains { $0.value == 0x20E3 }
            || scalars.contains { $0.properties.isEmoji && $0.value > 0x7F }
    }
    public static func toggled(_ value: String, in entries: [String]) -> [String] {
        let target = key(value)
        if entries.contains(where: { key($0) == target }) { return entries.filter { key($0) != target } }
        return entries + [value]
    }
}
