import Foundation

public enum ConnectionPhase: String, Sendable {
    case disconnected = "Disconnected", connecting = "Connecting…", signIn = "Sign in", authenticating = "Signing in…"
    case suspended = "Waiting for connection…"
    case recovering = "Checking for new messages…", ready = "Connected", reconnecting = "Reconnecting…"
}

public struct SessionSnapshot: Sendable {
    public var phase: ConnectionPhase = .disconnected
    public var server: JSONObject = [:]
    public var you: JSONObject = [:]
    public var store = RecordStore()
    public var error: String?
    public var requestCooldowns: [RequestCooldown] = []
    public func cooldown(for method: String, hasUploads: Bool = false, now: Date = Date()) -> RequestCooldown? {
        requestCooldowns.filter { $0.retryAt > now && $0.matches(method: method, hasUploads: hasUploads) }.max { $0.retryAt < $1.retryAt }
    }
    public var roomListingRetryAt: Date?
    public var pendingSignIn: String?
    public var recoveringRooms: Set<String> = []
    public var history: [String: RoomHistory] = [:]
    public func historyKey(_ room: String) -> String { supports("rooms") ? room : "" }
    public func roomHistory(_ room: String) -> RoomHistory? { history[historyKey(room)] }
    public var isGuest = false
    public var readReceipts: [String: [String: UInt64]] = [:]
    public var mutedUntil: [String: Date] = [:]
    public init() {}
    public func supports(_ feature: String) -> Bool { server.strings("capabilities").contains(feature) }
    public func canEditText(_ message: JSONObject, account: String) -> Bool {
        guard supports("edit"), !message.bool("deleted"), !account.isEmpty else { return false }
        return message.object("from").string("user_id") == account ||
            (supports("ext:editors") && message.object("ext").object("editors").string("body.text") == "mentioned" &&
             message.object("body").strings("mentions").contains(account))
    }
    public func notificationsMuted(room: String, mentioned: Bool, now: Date = Date()) -> Bool {
        if (mutedUntil[""] ?? .distantPast) > now { return true }
        let parent = store.rooms[room]?.string("parent_room_id") ?? room
        return !mentioned && [room, parent].contains { (mutedUntil[$0] ?? .distantPast) > now }
    }
    public mutating func receiveReadReceipt(_ params: JSONObject) -> Bool {
        guard supports("activity"), let room = params.string("room_id"),
              let user = params.object("from").string("user_id"), !user.isEmpty,
              let cursor = params.logID("read_message_id"), cursor > (readReceipts[room]?[user] ?? 0),
              readReceipts[room] != nil || readReceipts.count < 1000,
              readReceipts[room]?[user] != nil || (readReceipts[room]?.count ?? 0) < 2000 else { return false }
        readReceipts[room, default: [:]][user] = cursor
        return true
    }
    public func readers(of message: JSONObject, account: String) -> [String] {
        guard phase == .ready, message.object("from").string("user_id") == account,
              !message.bool("deleted"), let id = message.logID("message_id"),
              let room = message.string("room_id") else { return [] }
        return (readReceipts[room] ?? [:]).compactMap { user, cursor in
            user != account && cursor >= id && store.users[user]?.string("status") != "invisible" ? user : nil
        }.sorted()
    }
    public func canAddMembers(to room: String) -> Bool {
        !readOnly && (supports("ext:permissions") && you.object("ext").object("permissions")["add_members"] == .bool(true)
            || store.joined.contains(room) && store.rooms[room]?.bool("private") == true)
    }
    public func canMove(_ message: JSONObject) -> Bool {
        !readOnly && ((you.string("user_id") != nil && message.object("from").string("user_id") == you.string("user_id"))
            || supports("ext:permissions") && you.object("ext").object("permissions")["move_any"] == .bool(true))
    }
    public var privateRoomCount: Int {
        store.joined.filter { store.rooms[$0]?.bool("private") == true && store.rooms[$0]?.string("parent_room_id") == nil }.count
    }
    public var privateRoomLimit: Int? {
        guard supports("ext:settings"), let limit = server.object("ext").object("settings")["private_rooms"]?.number,
              limit.isFinite, limit >= 0 else { return nil }
        return Int(exactly: limit)
    }
    public var privateRoomLimitReached: Bool {
        guard let privateRoomLimit else { return false }
        return privateRoomCount >= privateRoomLimit
    }
    public var mediaOrigins: [String] { supports("ext:media") ? server.object("ext").object("media").strings("origins") : [] }
    public var readOnly: Bool {
        if supports("ext:permissions") { return you.object("ext").object("permissions")["write"] == .bool(false) }
        // Keep compatibility with older v8/v9 servers predating ext:permissions.
        return supports("ext:settings") && server.object("ext").object("settings")["guest_posting"] == .bool(false) && isGuest
    }
}

public enum SessionEvent: Sendable {
    case snapshot(SessionSnapshot)
    case token(String, String)
    case incoming(JSONObject)
    case avatarChanged(String)
    /// The signed-in user read `room` up to `message` elsewhere, such as on
    /// another device (§4.6). `unread` counts the later messages from others
    /// that the store held when the cursor arrived.
    case readCursor(room: String, message: String, unread: Int)
}
