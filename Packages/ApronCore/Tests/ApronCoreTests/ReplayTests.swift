import Foundation
import Testing
@testable import ApronCore

@Test func upstreamReplayFixtures() throws {
    let directory = Bundle.module.resourceURL!.appendingPathComponent("Fixtures/replay")
    let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil).filter { $0.pathExtension == "json" }
    #expect(files.count == 19)
    for file in files.sorted(by: { $0.path < $1.path }) {
        let fixture = try JSONDecoder().decode(JSONObject.self, from: Data(contentsOf: file))
        for variant in fixture.objects("variants") {
            var store = RecordStore()
            for step in variant.objects("steps") {
                if let receive = step["receive"] {
                    let frame = try JSONDecoder().decode(WireFrame.self, from: JSONEncoder().encode(receive))
                    if let result = frame.result {
                        store.applyHistory(result)
                        if result["joined"] != nil || result["not_joined"] != nil { store.applyListing(result) }
                    }
                    else { store.apply(frame) }
                }
                if let expected = step["expect"]?.object { check(store, expected, file.lastPathComponent, variant.string("name") ?? "") }
            }
            check(store, fixture.object("expected"), file.lastPathComponent, variant.string("name") ?? "")
        }
    }
}

private func check(_ store: RecordStore, _ expected: JSONObject, _ file: String, _ variant: String) {
    let ids = Set(store.rooms.keys).union(store.messages.values.compactMap { $0.string("room_id") }).sorted()
    let expectedRooms = expected.objects("rooms")
    #expect(ids == expectedRooms.compactMap { $0.string("room_id") }.sorted(), "\(file) / \(variant): room IDs")
    for expectedRoom in expectedRooms {
        let id = expectedRoom.string("room_id")!
        var actual = (store.rooms[id] ?? ["room_id": .string(id)]).filter { !["latest_log_id", "history_log_id", "member_count"].contains($0.key) }
        var messages = store.timeline(id)
        for index in messages.indices {
            let summary = store.reactionSummary(messages[index].string("message_id")!)
            if !summary.isEmpty {
                messages[index]["reactions"] = .array(summary.keys.sorted().map { emoji in
                    .object(["emoji": .string(emoji), "user_ids": .array(summary[emoji]!.map(JSONValue.string))])
                })
            }
        }
        actual["messages"] = .array(messages.map(JSONValue.object))
        if expectedRoom["members"] != nil {
            actual["members"] = .array((store.members[id] ?? []).sorted().map { user in
                .object(store.memberObjects[RecordKey(id, user)] ?? ["user_id": .string(user)])
            })
        }
        #expect(actual == expectedRoom, "\(file) / \(variant): \(id)")
    }
}

@Test func logIDsAndAddresses() throws {
    #expect(LogID("9")! < LogID("10")!)
    for invalid in ["", "0", "01", "-1", "1.0", "9007199254740992", "a"] { #expect(LogID(invalid) == nil) }
    #expect(try ServerAddress.normalize("chat.example").absoluteString == "wss://chat.example/")
    #expect(try ServerAddress.normalize("ws://localhost:8080/ws").path == "/ws")
    #expect(throws: ClientError.self) { try ServerAddress.normalize("ws://chat.example") }
    #expect(throws: ClientError.self) { try ServerAddress.normalize("wss://name:secret@chat.example") }
}

@Test func recoveryUsesSliceBoundsAndDetectsRetention() throws {
    var cursor = RecoveryCursor(checkpoint: 100)
    let page: JSONObject = ["latest_log_id": .string("1000"), "history_log_id": .string("90"), "first_log_id": .string("200"), "last_log_id": .string("700"), "more": .bool(true)]
    #expect(try !cursor.inspect(page))
    #expect(try cursor.advance(page))
    #expect(cursor.next == 701)
    #expect(cursor.head == 1000)
    #expect(try cursor.inspect(["latest_log_id": .string("2000"), "history_log_id": .string("1500")]))
    #expect(cursor.next == 1500)
    #expect(cursor.head == 2000)
    #expect(try cursor.inspect(["latest_log_id": .string("2000"), "history_log_id": .null]))
    #expect(cursor.next == 2001)
}

@Test func sameVersionRedactionAndIdentityClears() {
    var store = RecordStore()
    let record: JSONObject = ["message_id": .string("100"), "log_id": .string("100"), "room_id": .string("r"), "from": .object(["user_id": .string("u")]), "body": .object(["text": .string("secret")])]
    store.installMessage(record)
    var deleted = record; deleted["deleted"] = .bool(true)
    store.installMessage(deleted); store.installMessage(record)
    #expect(store.messages["100"]?["body"] == nil)
    store.mergeUser(["user_id": .string("u"), "name": .string("Ada")], complete: true)
    store.mergeUser(["user_id": .string("u"), "name": .string("")])
    #expect(store.displayName(["user_id": .string("u"), "name": .string("Stale")]) == "u")
}

@Test func externalSignInURLsAreSafeToOpen() throws {
    for valid in ["https://chat.example/login?p=abc", "http://localhost:8080/auth", "http://127.0.0.1/login", "http://[::1]/auth"] {
        #expect(try ExternalSignIn.url(valid).absoluteString == valid)
    }
    for invalid in ["", "/auth", "//chat.example/auth", "javascript:alert(1)", "file:///tmp/auth", "http://chat.example/auth", "https:///auth", "https://user:password@chat.example/", "http://localhost.evil.example/"] {
        #expect(throws: ClientError.self) { try ExternalSignIn.url(invalid) }
    }
    #expect(!ApronProtocol.supports(.string("9")))
    #expect(!ApronProtocol.supports(nil))
}

@Test func mentionsUseCompleteVersionedIDs() {
    #expect(MessageMentions.userIDs(in: "@ada@example.com @ada+chat@example.com @carol:b.example @carol@b.example.") ==
            ["ada@example.com", "ada+chat@example.com", "carol:b.example", "carol@b.example"])
    #expect(MessageMentions.userIDs(in: "@anna @annette @ann. @ann- @ann: @ann+ @ann@") == ["anna", "annette", "ann"])
    #expect(MessageMentions.userIDs(in: "mail@example.com é@ada 1@ada #room @~server @-ada") == [])
    #expect(MessageMentions.userIDs(in: "@ada@example.com", version: 8) == ["ada"])
    #expect(MessageMentions.userIDs(in: "@anna").intersection(["ann"]) == [])
}

@Test func newerRoomSnapshotsPreserveOmittedDeliveryButClearLoggedFields() {
    var store = RecordStore()
    store.applyListing(["joined": .array([.object([
        "room_id": .string("r"), "log_id": .string("100"), "title": .string("Before"),
        "description": .string("Old description"), "ext": .object(["old": .bool(true)]),
        "latest_log_id": .string("500"), "history_log_id": .string("50"), "member_count": .number(12),
        "members": .array([.object(["user_id": .string("ada")])])])])])
    store.apply(WireFrame(method: "room_update", params: ["updated": .array([.object([
        "room_id": .string("r"), "log_id": .string("200"), "title": .string("After")])])]))
    #expect(store.rooms["r"]?.string("title") == "After")
    #expect(store.rooms["r"]?["description"] == nil)
    #expect(store.rooms["r"]?["ext"] == nil)
    #expect(store.rooms["r"]?.string("latest_log_id") == "500")
    #expect(store.rooms["r"]?.string("history_log_id") == "50")
    #expect(store.rooms["r"]?["member_count"] == .number(12))
    #expect(store.members["r"] == ["ada"])
}

@Test(arguments: ["50", "100", "200"])
func liveRoomDeliveryUpdatesRegardlessOfLoggedVersion(version: String) {
    var store = RecordStore()
    store.installRoom(["room_id": .string("r"), "log_id": .string("100"),
                       "latest_log_id": .string("500"), "history_log_id": .string("50"), "member_count": .number(12)])
    store.applyListing(["updated": .array([.object([
        "room_id": .string("r"), "log_id": .string(version),
        "latest_log_id": .string("600"), "history_log_id": .null, "member_count": .number(0)])])])
    #expect(store.rooms["r"]?.string("latest_log_id") == "600")
    #expect(store.rooms["r"]?["history_log_id"] == .null)
    #expect(store.rooms["r"]?["member_count"] == .number(0))
}

@Test(arguments: ["50", "100", "200"])
func historyRoomRecordsCannotReplaceDeliveryState(version: String) {
    var store = RecordStore()
    store.installRoom(["room_id": .string("r"), "log_id": .string("100"), "title": .string("Current"),
                       "latest_log_id": .string("500"), "history_log_id": .string("50"), "member_count": .number(12)])
    let historical: JSONObject = ["room_id": .string("r"), "log_id": .string(version), "title": .string("History"),
                                  "latest_log_id": .string("300"), "history_log_id": .null, "member_count": .number(1),
                                  "members": .array([.object(["user_id": .string("obsolete")])])]
    store.applyHistory(["rooms": .array([.object(historical)])])
    #expect(store.rooms["r"]?.string("title") == (version == "200" ? "History" : "Current"))
    #expect(store.rooms["r"]?.string("latest_log_id") == "500")
    #expect(store.rooms["r"]?.string("history_log_id") == "50")
    #expect(store.rooms["r"]?["member_count"] == .number(12))
    #expect(store.members["r"] == nil)

    var fresh = RecordStore()
    fresh.applyHistory(["rooms": .array([.object(historical)])])
    #expect(fresh.rooms["r"]?.string("title") == "History")
    #expect(fresh.rooms["r"]?["latest_log_id"] == nil)
    #expect(fresh.rooms["r"]?["history_log_id"] == nil)
    #expect(fresh.rooms["r"]?["member_count"] == nil)
}

@Test func offlineSeenIsClearedWithPresenceAndNeverBecomesChosenStatus() {
    var store = RecordStore()
    let offline: JSONObject = ["user_id": .string("ada"), "status": .string("offline"), "seen": .string("1724803600000")]
    store.mergeUser(offline, complete: true)
    store.mergeUser(["user_id": .string("ada"), "name": .string("Ada")])
    #expect(store.users["ada"]?.string("seen") == "1724803600000")
    store.mergeUser(["user_id": .string("ada"), "status": .string("idle")])
    #expect(store.users["ada"]?["seen"] == nil)
    store.mergeUser(offline)
    store.mergeUser(["user_id": .string("ada"), "status": .string("offline")])
    #expect(store.users["ada"]?["seen"] == nil)
    store.ownID = "ada"
    store.mergeUser(["user_id": .string("ada"), "status": .string("invisible")], own: true)
    store.mergeUser(offline, complete: true)
    #expect(store.users["ada"]?.string("status") == "invisible")
    #expect(store.users["ada"]?["seen"] == nil)
}

@Test func v10RoleMentionsExpandOnlyProvidedRoomMembers() {
    let members: [JSONObject] = [
        ["user_id": .string("ada"), "roles": .array([.string("ops")])],
        ["user_id": .string("ben"), "roles": .array([.string("ops"), .string("admin")])],
        ["user_id": .string("carol"), "roles": .array([.string("other")])]
    ]
    #expect(MessageMentions.userIDs(in: "@&ops @&admin @ada", version: 10, members: members) == ["ada", "ben"])
    #expect(MessageMentions.userIDs(in: "x@&ops @&op @&unknown", version: 10, members: members).isEmpty)
    #expect(MessageMentions.userIDs(in: "@&ops", version: 9, members: members).isEmpty)
    #expect(MessageMentions.userIDs(in: "@&ops", version: 10).isEmpty)
    #expect(!ExternalSignIn.supports(.number(9)))
    #expect(ExternalSignIn.supports(.number(11)))
}

@Test func externalSignInBuildsAnOAuthRequestForTheConnectedServer() throws {
    for (address, origin) in [("wss://chat.example/ws", "https://chat.example"), ("wss://Chat.Example:443/", "https://chat.example"),
                              ("wss://chat.example:8443/a?b", "https://chat.example:8443"), ("ws://127.0.0.1:8080/", "http://127.0.0.1:8080"),
                              ("ws://[::1]:9/", "http://[::1]:9")] {
        #expect(ExternalSignIn.origin(of: URL(string: address)!) == origin)
    }
    #expect(ExternalSignIn.origin(of: URL(string: "https://chat.example/")!) == nil)
    // RFC 7636 appendix B.
    #expect(ExternalSignIn.PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk").challenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    let random = ExternalSignIn.PKCE.random()
    #expect(random.verifier.count == 43 && random != ExternalSignIn.PKCE.random())
    let page = URL(string: "https://chat.example/oauth/authorize?provider=git%2Bhub&state=server&scope=a+b")!
    let pkce = ExternalSignIn.PKCE(verifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
    let url = try #require(ExternalSignIn.authorizationURL(page, clientID: "chat.sidetable.mac", redirectURI: "chat.sidetable.mac:/signed-in",
                                                           pkce: pkce, state: "s1", resource: "https://chat.example"))
    #expect(url.absoluteString == "https://chat.example/oauth/authorize?provider=git%2Bhub&scope=a+b&response_type=code"
        + "&client_id=chat.sidetable.mac&redirect_uri=chat.sidetable.mac%3A%2Fsigned-in&code_challenge=E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        + "&code_challenge_method=S256&state=s1&resource=https%3A%2F%2Fchat.example")
    let begin = try ExternalSignIn.Begin(["external": .object(["url": .string("https://chat.example/a")])])
    #expect(begin.url.absoluteString == "https://chat.example/a" && begin.issuer == nil)
    #expect(throws: ClientError.self) { try ExternalSignIn.Begin(["url": .string("https://chat.example/a")]) }
}

@Test func completedAppendSnapshotReplacesLiveEmbed() {
    var store = RecordStore()
    let initial: JSONObject = ["message_id": .string("100"), "log_id": .string("100"), "room_id": .string("r"),
        "from": .object(["user_id": .string("planner")]),
        "body": .object(["text": .string("Plan: "), "embeds": .array([.object([
            "kind": .string("append"), "embed_id": .string("live"), "url": .string("https://chat.example/a/live")])])])]
    store.apply(WireFrame(method: "message", params: initial))
    var completed = initial
    completed["log_id"] = .string("101")
    completed["body"] = .object(["text": .string("Plan: done")])
    store.apply(WireFrame(method: "message", params: completed))
    #expect(store.timeline("r").first?.object("body").string("text") == "Plan: done")
    #expect(store.timeline("r").first?.object("body").objects("embeds").isEmpty == true)
    store.apply(WireFrame(method: "message", params: initial))
    #expect(store.timeline("r").first?.object("body").string("text") == "Plan: done")
}

@Test func protocolWarningsDoNotTreatReviewedOrMalformedVersionsAsMismatches() {
    for version in [8.0, 9.0, 10.0, 11.0] {
        #expect(ApronProtocol.compatibilityWarning(.number(version)) == nil)
    }
    for value: JSONValue? in [nil, .null, .string("11"), .number(0), .number(-1)] {
        #expect(ApronProtocol.validVersion(value) == nil)
        #expect(ApronProtocol.compatibilityWarning(value) == nil)
    }
    #expect(ApronProtocol.compatibilityWarning(.number(12))?.contains("version 12") == true)
    #expect(ExternalSignIn.supports(.number(12)))
    #expect(MessageMentions.userIDs(in: "@&ops", version: 11, members: [
        ["user_id": .string("ada"), "roles": .array([.string("ops")])]
    ]) == ["ada"])
}

@Test func signInLabelsAndExternalOptionsAreBoundedAndTyped() {
    let server: JSONObject = ["labels": .object(["external": .string("  Acme\nSSO  "), "token": .number(1),
                                                 "email": .string(String(repeating: "x", count: 50)), "guest": .string(" \t ")])]
    #expect(SignInLabels.label("external", server: server) == "Acme SSO")
    #expect(SignInLabels.label("token", server: server) == nil && SignInLabels.label("guest", server: server) == nil)
    #expect(SignInLabels.label("email", server: server) == String(repeating: "x", count: 39) + "…")
    #expect(SignInLabels.label("webauthn", server: [:]) == nil)

    var options: JSONObject = ["capabilities": .array([.string("ext:auth_external")]), "ext": .object(["auth_external": .object(["options": .array([
        .object(["id": .string("sso"), "label": .string("Acme SSO")]),
        .object(["id": .string("github"), "label": .string("GitHub")]),
        .object(["id": .string("github"), "label": .string("Duplicate")]),
        .object(["id": .string(String(repeating: "a", count: 65)), "label": .string("Too long")]),
        .object(["id": .number(3), "label": .string("Wrong type")]),
        .string("not an object")
    ])])])]
    #expect(ExternalSignIn.options(options) == [.init(id: "sso", label: "Acme SSO"), .init(id: "github", label: "GitHub")])
    options["capabilities"] = .array([])
    #expect(ExternalSignIn.options(options).isEmpty)
    let single: JSONObject = ["capabilities": .array([.string("ext:auth_external")]), "ext": .object(["auth_external": .object(["options": .array([
        .object(["id": .string("sso"), "label": .string("Acme SSO")])])])])]
    #expect(ExternalSignIn.options(single).isEmpty)
}
