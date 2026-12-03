import Foundation
import Testing
@testable import ApronCore

@Test func reactionComparisonCollapsesPresentationSelectorsPerUser() {
    var store = RecordStore()
    store.reactions[RecordKey("1", "ada")] = ["emojis": .array([.string("❤"), .string("❤️"), .string(":party:")])]
    store.reactions[RecordKey("1", "bob")] = ["emojis": .array([.string("❤️")])]
    #expect(store.reactionSummary("1") == ["❤": ["ada", "bob"], ":party:": ["ada"]])
    #expect(store.reactions[RecordKey("1", "ada")]?.strings("emojis") == ["❤", "❤️", ":party:"])
    #expect(ReactionEntry.toggled("❤", in: ["❤️", "❤", ":removed:"]) == [":removed:"])
    #expect(ReactionEntry.toggled("👍", in: [":removed:"]) == [":removed:", "👍"])
    for value in ["❤", "❤️", "👍🏽", "🏳️‍🌈", "👨‍👩‍👧", "1️⃣"] { #expect(ReactionEntry.isEmoji(value)) }
    for value in ["1", "a", ":party:", "👍👍", ""] { #expect(!ReactionEntry.isEmoji(value)) }
}

@Test func permissionsUseTypedDefaultsAndCurrentCapabilities() {
    var snapshot = SessionSnapshot()
    snapshot.server = ["capabilities": .array([.string("ext:permissions"), .string("ext:settings")]),
                       "ext": .object(["settings": .object(["guest_posting": .bool(false)])])]
    snapshot.isGuest = true
    snapshot.you = ["user_id": .string("ada"), "roles": .array([.string("admin")])]
    #expect(!snapshot.readOnly) // New permissions override the obsolete guest setting.
    let other: JSONObject = ["from": .object(["user_id": .string("bob")])]
    #expect(!snapshot.canMove(other))
    #expect(!snapshot.canAddMembers(to: "public"))
    snapshot.store.rooms["private"] = ["private": .bool(true)]
    snapshot.store.joined.insert("private")
    #expect(snapshot.canAddMembers(to: "private"))
    snapshot.you["ext"] = .object(["permissions": .object(["write": .string("false"), "add_members": .bool(true), "move_any": .bool(true)])])
    #expect(!snapshot.readOnly && snapshot.canMove(other) && snapshot.canAddMembers(to: "public"))
    snapshot.you["ext"] = .object(["permissions": .object(["write": .bool(false)])])
    #expect(snapshot.readOnly && !snapshot.canAddMembers(to: "private"))
    snapshot.server = [:]
    #expect(!snapshot.readOnly && !snapshot.canMove(other))
    #expect(snapshot.canMove(["from": .object(["user_id": .string("ada")])]))
}

@Test func privateRoomLimitsExcludeThreadsAndUnjoinedRooms() {
    var snapshot = SessionSnapshot()
    snapshot.server = ["capabilities": .array([.string("ext:settings")]), "ext": .object(["settings": .object(["private_rooms": .number(2)])])]
    snapshot.store.rooms = ["a": ["private": .bool(true)], "b": ["private": .bool(true)],
                            "thread": ["private": .bool(true), "parent_room_id": .string("a")]]
    snapshot.store.joined = ["a", "thread"]
    #expect(snapshot.privateRoomCount == 1)
    #expect(snapshot.privateRoomLimit == 2)
    #expect(!snapshot.privateRoomLimitReached)
    snapshot.store.joined.insert("b")
    #expect(snapshot.privateRoomCount == 2)
    #expect(snapshot.privateRoomLimitReached)
    snapshot.server["capabilities"] = .array([])
    #expect(snapshot.privateRoomLimit == nil)
    #expect(!snapshot.privateRoomLimitReached)
}

@Test func serverAddressesNormalizeEquivalentURIsWithoutMergingDistinctPaths() throws {
    #expect(try ServerAddress.normalize("WSS://CHAT.example:443/a/../%7ews/%2f?q=%7e%2f").absoluteString == "wss://chat.example/~ws/%2F?q=~%2F")
    #expect(try ServerAddress.normalize("ws://localhost:80") == ServerAddress.normalize("ws://LOCALHOST/"))
    #expect(try ServerAddress.normalize("wss://chat.example/a//b") != ServerAddress.normalize("wss://chat.example/a/b"))
    #expect(try ServerAddress.normalize("wss://chat.example/%2E%2E/ws") == ServerAddress.normalize("wss://chat.example/ws"))
    #expect(try ServerAddress.normalize("wss://chat.example/a/") != ServerAddress.normalize("wss://chat.example/a"))
}

@Test func userTextRemovesOverridesWithoutChangingOrdinaryRTLText() {
    let source = "שלום ملف\u{202E}exe.txt\u{202C}"
    #expect(UserText.clean(source) == "שלום ملفexe.txt")
    #expect(UserText.isolated("\u{2069}אב\u{2066}") == "\u{2068}אב\u{2069}")
}

@Test func categorizedCooldownsRespectScopeAccountAndExpiration() throws {
    var limits = RequestLimits()
    let now = Date(timeIntervalSince1970: 100)
    let error = RPCError(code: -32002, message: "Slow down", data: .object(["retry_after": .number(10), "ext": .object(["limits": .string("write")])]))
    limits.record(error, method: "message", params: [:], account: "ada", extended: true, now: now)
    #expect(throws: RPCError.self) { try limits.check(method: "reactions", params: [:], account: "ada", now: now) }
    try limits.check(method: "command", params: [:], account: "ada", now: now)
    try limits.check(method: "history", params: [:], account: "ada", now: now)
    try limits.check(method: "message", params: [:], account: "bob", now: now)
    try limits.check(method: "message", params: [:], account: "ada", now: now.addingTimeInterval(10))
    limits.record(error, method: "history", params: [:], account: "ada", extended: true, now: now)
    // A category on a method it cannot count falls back to that method alone.
    try limits.check(method: "message", params: [:], account: "ada", now: now)
    #expect(throws: RPCError.self) { try limits.check(method: "history", params: [:], account: "ada", now: now) }
}

@Test func uploadCooldownCountsOnlyNewUploadsAndRequiresCapability() throws {
    let now = Date(timeIntervalSince1970: 100)
    let upload: JSONObject = ["body": .object(["embeds": .array([.object(["kind": .string("upload")])])])]
    let existing: JSONObject = ["body": .object(["embeds": .array([.object(["kind": .string("upload"), "embed_id": .string("e1")])])])]
    let error = RPCError(code: -32002, message: "Wait", data: .object(["retry_after": .number(10), "ext": .object(["limits": .string("upload")])]))
    var limits = RequestLimits()
    limits.record(error, method: "message", params: upload, account: "ada", extended: true, now: now)
    #expect(throws: RPCError.self) { try limits.check(method: "command", params: upload, account: "ada", now: now) }
    try limits.check(method: "message", params: existing, account: "ada", now: now)
    try limits.check(method: "message", params: [:], account: "ada", now: now)
    var legacy = RequestLimits()
    legacy.record(error, method: "message", params: upload, account: "ada", extended: false, now: now)
    try legacy.check(method: "command", params: upload, account: "ada", now: now)
}

@Test func visibleCooldownsAreAccountScopedAndExpireWithoutNewFrames() {
    let now = Date(timeIntervalSince1970: 100)
    var limits = RequestLimits()
    limits.record(RPCError(code: -32002, message: "Wait", data: .object(["retry_after": .number(12.5), "ext": .object(["limits": .string("write")])])),
                  method: "message", params: [:], account: "ada", extended: true, now: now)
    #expect(limits.current(account: "bob", now: now).isEmpty)
    var snapshot = SessionSnapshot()
    snapshot.requestCooldowns = limits.current(account: "ada", now: now)
    #expect(snapshot.cooldown(for: "message", now: now)?.remainingSeconds(at: now) == 13)
    #expect(snapshot.cooldown(for: "command", now: now) == nil)
    #expect(snapshot.cooldown(for: "reactions", now: now.addingTimeInterval(13)) == nil)
    snapshot.requestCooldowns.append(RequestCooldown(scope: .upload, retryAt: now.addingTimeInterval(20)))
    #expect(snapshot.cooldown(for: "command", hasUploads: true, now: now)?.remainingSeconds(at: now) == 20)
    #expect(snapshot.cooldown(for: "command", hasUploads: false, now: now) == nil)
}

@Test func privateRoomQuotaHandlesZeroAndInvalidLimits() {
    var snapshot = SessionSnapshot()
    for limit in [0.0, -1, 1.5, Double.infinity] {
        snapshot.server = ["capabilities": .array([.string("ext:settings")]), "ext": .object(["settings": .object(["private_rooms": .number(limit)])])]
        #expect(snapshot.privateRoomLimit == (limit == 0 ? 0 : nil))
        #expect(snapshot.privateRoomLimitReached == (limit == 0))
    }
}

@Test func roomMuteAllowsMentionsButGlobalMuteStillWins() {
    var state = SessionSnapshot()
    state.store.rooms["thread"] = ["room_id": .string("thread"), "parent_room_id": .string("room")]
    let now = Date()
    state.mutedUntil["room"] = now.addingTimeInterval(100)
    #expect(state.notificationsMuted(room: "thread", mentioned: false, now: now))
    #expect(!state.notificationsMuted(room: "thread", mentioned: true, now: now))
    state.mutedUntil[""] = now.addingTimeInterval(100)
    #expect(state.notificationsMuted(room: "thread", mentioned: true, now: now))
    #expect(!state.notificationsMuted(room: "thread", mentioned: false, now: now.addingTimeInterval(101)))
}

@Test func sharedEditingRequiresExactGrantMentionAndCapability() {
    var state = SessionSnapshot()
    state.server = ["capabilities": .array([.string("edit"), .string("ext:editors")])]
    var message: JSONObject = ["from": .object(["user_id": .string("alice")]), "body": .object(["mentions": .array([.string("bob")])]), "ext": .object(["editors": .object(["body.text": .string("mentioned")])])]
    #expect(state.canEditText(message, account: "alice"))
    #expect(state.canEditText(message, account: "bob"))
    #expect(!state.canEditText(message, account: "carol"))
    message["ext"] = .object(["editors": .object(["body": .string("mentioned")])])
    #expect(!state.canEditText(message, account: "bob"))
    message["ext"] = .object(["editors": .object(["body.text": .string("everyone")])])
    #expect(!state.canEditText(message, account: "bob"))
    state.server = ["capabilities": .array([.string("edit")])]
    message["ext"] = .object(["editors": .object(["body.text": .string("mentioned")])])
    #expect(!state.canEditText(message, account: "bob"))
}

@Test func readReceiptsAdvanceOnlyAndNeverClaimUnreadOrInvisibleUsersRead() {
    var state = SessionSnapshot()
    state.phase = .ready
    state.server = ["capabilities": .array([.string("activity")])]
    func activity(_ id: String, _ cursor: String) -> JSONObject {
        ["room_id": .string("room"), "from": .object(["user_id": .string(id)]), "read_message_id": .string(cursor)]
    }
    let first = state.receiveReadReceipt(activity("bob", "102")); #expect(first)
    let old = state.receiveReadReceipt(activity("bob", "100")); #expect(!old)
    let bad = state.receiveReadReceipt(activity("bob", "bogus")); #expect(!bad)
    let own = state.receiveReadReceipt(activity("alice", "110")); #expect(own)
    let message: JSONObject = ["message_id": .string("101"), "room_id": .string("room"), "from": .object(["user_id": .string("alice")])]
    #expect(state.readers(of: message, account: "alice") == ["bob"])
    state.store.users["bob"] = ["user_id": .string("bob"), "status": .string("invisible")]
    #expect(state.readers(of: message, account: "alice").isEmpty)
    state.phase = .disconnected
    #expect(state.readers(of: message, account: "alice").isEmpty)
}

@Test func reactionsKeepTheOrderInWhichTheyFirstAppeared() {
    var store = RecordStore()
    func react(_ user: String, _ logID: String, _ emojis: [String]) {
        store.apply(WireFrame(method: "reactions", params: ["log_id": .string(logID), "message_id": .string("1"), "room_id": .string("r"),
            "reactions": .array([.object(["from": .object(["user_id": .string(user)]), "emojis": .array(emojis.map(JSONValue.string))])])]))
    }
    react("ada", "100", ["🎉", "👍", "🎉"])
    react("bob", "101", ["❤️", "👍"])
    react("cy", "102", [":party:"])
    #expect(store.reactionOrder("1") == ["🎉", "👍", "❤", ":party:"])
    #expect(store.reactions[RecordKey("1", "ada")]?.strings("emojis") == ["🎉", "👍"])
    // Removing and re-adding keys never moves them; older history fills in earlier positions.
    react("ada", "103", ["🎉"])
    react("bob", "104", ["❤️"])
    #expect(store.reactionOrder("1") == ["🎉", "❤", ":party:"])
    react("bob", "105", ["👍", "❤️"])
    #expect(store.reactionOrder("1") == ["🎉", "👍", "❤", ":party:"])
    react("dee", "99", [":party:"])
    #expect(store.reactionOrder("1") == [":party:", "🎉", "👍", "❤"])
    #expect(Set(store.reactionOrder("1")) == Set(store.reactionSummary("1").keys))
}

@Test func accountRemovalForgetsTheUserAndTheirRecords() throws {
    var store = RecordStore()
    let frames = [
        #"{"method":"message","params":{"message_id":"10","log_id":"10","room_id":"general","from":{"user_id":"ada"},"body":{"text":"hi"}}}"#,
        #"{"method":"message","params":{"message_id":"11","log_id":"11","room_id":"general","from":{"user_id":"bob"},"reply_to":{"message_id":"10"},"body":{"text":"hello"}}}"#,
        #"{"method":"reactions","params":{"message_id":"11","log_id":"12","room_id":"general","reactions":[{"from":{"user_id":"ada"},"emojis":["👍"]},{"from":{"user_id":"cy"},"emojis":["🎉"]}]}}"#,
        #"{"method":"reactions","params":{"message_id":"10","log_id":"13","room_id":"general","reactions":[{"from":{"user_id":"bob"},"emojis":["❤"]}]}}"#,
        #"{"method":"user","params":{"new":{"user_id":"ada","name":"Ada"}}}"#,
    ]
    for frame in frames { store.apply(try JSONDecoder().decode(WireFrame.self, from: Data(frame.utf8))) }
    store.applyHistory(["memberships": .array([.object(["log_id": .string("9"), "room_id": .string("general"), "members": .array([
        .object(["user": .object(["user_id": .string("ada")]), "joined": .bool(true)]),
        .object(["user": .object(["user_id": .string("bob")]), "joined": .bool(true)]),
    ])])])])
    #expect(store.members["general"] == ["ada", "bob"])

    let removal = #"{"method":"user","params":{"new":{},"old":{"user_id":"ada"}}}"#
    store.apply(try JSONDecoder().decode(WireFrame.self, from: Data(removal.utf8)))
    #expect(store.users["ada"] == nil)
    #expect(store.messages["10"] == nil)
    #expect(store.timeline("general").compactMap { $0.string("message_id") } == ["11"])
    #expect(store.reactionSummary("11") == ["🎉": ["cy"]])
    #expect(store.reactions[RecordKey("10", "bob")] == nil)
    #expect(store.members["general"] == ["bob"])
    #expect(store.memberships[RecordKey("general", "ada")] == nil)
    #expect(store.messages["11"]?.object("reply_to").string("message_id") == "10")
}
