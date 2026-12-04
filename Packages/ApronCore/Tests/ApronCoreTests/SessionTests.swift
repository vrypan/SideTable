import Foundation
import Testing
@testable import ApronCore

actor ScriptedTransport: ChatTransport {
    var queued: [WireFrame] = []
    var receiver: CheckedContinuation<WireFrame, any Error>?
    var closed = false
    var sent: [WireFrame] = []
    var pages: [JSONObject] = []
    var ignore = Set<String>()
    var authResults: [JSONObject] = []
    var listingError: RPCError?
    var listingResult: JSONObject?
    var listingNotifications: [WireFrame] = []
    var holdClose = false
    var closing = false
    private var closeContinuation: CheckedContinuation<Void, Never>?
    init(capabilities: [String] = [], pages: [JSONObject] = [], version: Double = 9, auth: [String] = ["guest"], authResults: [JSONObject] = [],
         serverFields: JSONObject = [:]) {
        self.authResults = authResults
        self.pages = pages
        queued.append(WireFrame(method: "server", params: (["apron": .number(version), "auth": .array(auth.map(JSONValue.string)),
            "capabilities": .array(capabilities.map(JSONValue.string))] as JSONObject).merging(serverFields) { $1 }))
    }
    func send(_ frame: WireFrame) async throws {
        sent.append(frame)
        guard let id = frame.id, !ignore.contains(frame.method ?? "") else { return }
        if frame.method == "room_list", let error = listingError {
            listingError = nil; push(WireFrame(id: id, error: error)); return
        }
        if frame.method == "room_list" { for notification in listingNotifications { push(notification) } }
        let result: JSONObject
        switch frame.method {
        case "auth": result = authResults.isEmpty ? ["you": .object(["user_id": .string("ada")])] : authResults.removeFirst()
        case "room_list": result = listingResult ?? ["joined": .array([.object(["room_id": .string("general"), "log_id": .string("100"), "latest_log_id": .string("200"), "history_log_id": .string("100")])])]
        case "history": result = pages.isEmpty ? ["latest_log_id": .string("200"), "history_log_id": .string("100"), "more": .bool(false)] : pages.removeFirst()
        default: result = [:]
        }
        push(WireFrame(id: id, result: result))
    }
    func receive() async throws -> WireFrame {
        if closed { throw ClientError.disconnected }
        if !queued.isEmpty { return queued.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    func close() async {
        closed = true; receiver?.resume(throwing: ClientError.disconnected); receiver = nil
        closing = true
        if holdClose { await withCheckedContinuation { closeContinuation = $0 } }
    }
    func pauseClose() { holdClose = true }
    func finishClose() { holdClose = false; closeContinuation?.resume(); closeContinuation = nil }
    func push(_ frame: WireFrame) {
        if let receiver { self.receiver = nil; receiver.resume(returning: frame) }
        else { queued.append(frame) }
    }
    func ignoreMethod(_ method: String) { ignore.insert(method) }
    func setListingNotifications(_ notifications: [WireFrame]) { listingNotifications = notifications }
    func setListing(_ result: JSONObject) { listingResult = result }
    func failNextListing(after seconds: Double) {
        listingError = RPCError(code: -32002, message: "Room listing limited", data: .object(["retry_after": .number(seconds)]))
    }
}

private func waitUntil(_ session: ApronSession, _ phase: ConnectionPhase) async throws {
    for _ in 0..<100 {
        if await session.snapshot().phase == phase { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw ClientError.timeout
}

@Test func sessionAuthenticatesMinimalServerAndTimesOutRequests() async throws {
    let socket = ScriptedTransport()
    let session = ApronSession(transportFactory: { socket }, requestTimeout: .milliseconds(30))
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    #expect(await session.snapshot().phase == .ready)
    #expect(await session.snapshot().store.joined == [""])
    await socket.ignoreMethod("message")
    await #expect(throws: ClientError.self) { try await session.perform("message", params: ["body": .object(["text": .string("test")])]) }
    await session.stop()
}

@Test func sessionRecoversThroughCompactedBounds() async throws {
    let message: JSONObject = ["message_id": .string("150"), "log_id": .string("150"), "room_id": .string("general"), "from": .object(["user_id": .string("u")]), "body": .object(["text": .string("history")])]
    let pages: [JSONObject] = [
        ["latest_log_id": .string("100"), "history_log_id": .string("100"), "more": .bool(false)],
        ["latest_log_id": .string("200"), "history_log_id": .string("100"), "more": .bool(true), "first_log_id": .string("101"), "last_log_id": .string("175"), "messages": .array([.object(message)])],
        ["latest_log_id": .string("250"), "history_log_id": .string("100"), "more": .bool(false), "first_log_id": .string("200"), "last_log_id": .string("200")]
    ]
    let socket = ScriptedTransport(capabilities: ["rooms", "history"], pages: pages)
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    try await session.loadRoom("general", trigger: .refresh)
    #expect(await session.snapshot().store.messages["150"]?.object("body").string("text") == "history")
    let requests = await socket.sent.filter { $0.method == "history" }
    #expect(requests.last?.params?.string("after") == "176")
    #expect(requests.last?.params?.string("before") == "200")
    await session.stop()
}

@Test func stopCompletesPendingRequests() async throws {
    let socket = ScriptedTransport()
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await socket.ignoreMethod("message")
    let send = Task { try await session.perform("message", params: [:]) }
    try await Task.sleep(for: .milliseconds(10))
    await session.stop()
    await #expect(throws: ClientError.self) { try await send.value }
}

@Test func minimalServerLiveRoomDoesNotRequireRoomsCapability() async throws {
    let socket = ScriptedTransport()
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await socket.push(WireFrame(method: "message", params: ["message_id": .string("100"), "log_id": .string("100"), "room_id": .string("lobby"), "from": .object(["user_id": .string("u")])]))
    try await Task.sleep(for: .milliseconds(30))
    #expect(await session.snapshot().store.joined.contains("lobby"))
    await session.stop()
}

@Test func partialOwnUserExtensionsPreservePermissionsAndReplaceIndividualKeys() async throws {
    let permissions: JSONObject = ["write": .bool(false), "move_any": .bool(true)]
    let socket = ScriptedTransport(capabilities: ["ext:permissions"], authResults: [["you": .object([
        "user_id": .string("ada"), "ext": .object(["permissions": .object(permissions)])])]])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    for bio in ["Hello", ""] {
        await socket.push(WireFrame(method: "user", params: ["you": .object([
            "user_id": .string("ada"), "ext": .object(["bio": .string(bio)])])]))
        try await eventually { await session.snapshot().you.object("ext").string("bio") == bio }
        let snapshot = await session.snapshot()
        #expect(snapshot.readOnly)
        #expect(snapshot.you.object("ext").object("permissions") == permissions)
        #expect(snapshot.store.users["ada"]?.object("ext") == snapshot.you.object("ext"))
    }
    await socket.push(WireFrame(method: "user", params: ["you": .object([
        "user_id": .string("ada"), "ext": .object(["permissions": .object([:])])])]))
    try await eventually { await session.snapshot().readOnly == false }
    #expect(await session.snapshot().you.object("ext").string("bio") == "")
    #expect(await session.snapshot().you.object("ext").object("permissions").isEmpty == true)
    await session.stop()
}

@Test func repeatedAvatarURLPatchesEmitRefreshEvents() async throws {
    let socket = ScriptedTransport()
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    let source = "https://cdn.example/avatar.png"
    let patch = WireFrame(method: "user", params: ["new": .object([
        "user_id": .string("ada"), "avatar": .string(source)
    ])])
    await socket.push(patch); await socket.push(patch)
    try await Task.sleep(for: .milliseconds(30))
    await session.stop()
    var refreshes: [String] = []
    for await event in session.events {
        if case .avatarChanged(let value) = event { refreshes.append(value) }
        if case .snapshot(let snapshot) = event, snapshot.phase == .disconnected { break }
    }
    #expect(refreshes == [source, source])
}

private actor TransportSequence {
    var sockets: [ScriptedTransport]
    var count = 0
    init(_ sockets: [ScriptedTransport]) { self.sockets = sockets }
    func next() -> ScriptedTransport {
        count += 1
        return sockets.isEmpty ? ScriptedTransport() : sockets.removeFirst()
    }
}

private func eventually(_ condition: () async -> Bool) async throws {
    for _ in 0..<200 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw ClientError.timeout
}

@Test func oldSocketShutdownCannotOverwriteNewConnectionOrReplaySend() async throws {
    let first = ScriptedTransport(), second = ScriptedTransport()
    await first.pauseClose()
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await first.ignoreMethod("message")
    let send = Task { try await session.perform("message", params: [:], id: "uncertain-send") }
    try await eventually { await first.sent.contains { $0.id == "uncertain-send" } }
    let stop = Task { await session.stop() }
    try await eventually { await first.closing }
    // Requests complete even while transport shutdown is still blocked.
    await #expect(throws: ClientError.self) { try await send.value }
    await session.start(); try await waitUntil(session, .ready)
    await first.finishClose(); await stop.value
    #expect(await session.snapshot().phase == .ready)
    #expect(await second.sent.allSatisfy { $0.method != "message" })
    _ = try await session.perform("me", params: [:]) // New transport remains installed.
    await session.stop()
}

@Test func unavailableConnectionsPauseAndResumeOnceWithoutRestartingStoppedSessions() async throws {
    let first = ScriptedTransport(), second = ScriptedTransport()
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.setConnectionAvailable(false)
    await session.start()
    #expect(await session.snapshot().phase == .suspended)
    #expect(await sockets.count == 0)
    await session.setConnectionAvailable(true)
    await session.setConnectionAvailable(true)
    try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await session.setConnectionAvailable(false)
    #expect(await session.snapshot().phase == .suspended)
    #expect(await first.closed)
    await session.setConnectionAvailable(true)
    try await waitUntil(session, .ready)
    #expect(await sockets.count == 2)
    await session.stop()
    await session.setConnectionAvailable(false); await session.setConnectionAvailable(true)
    #expect(await session.snapshot().phase == .disconnected)
    #expect(await sockets.count == 2)
}

@Test func interruptedAutomaticAuthenticationDoesNotChangeStoppedState() async throws {
    let first = ScriptedTransport(), second = ScriptedTransport()
    await second.ignoreMethod("auth")
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await session.reconnect()
    try await eventually { await second.sent.contains { $0.method == "auth" } }
    await session.stop()
    // Drain the failed automatic sign-in continuation before checking the phase.
    try await Task.sleep(for: .milliseconds(20))
    #expect(await session.snapshot().phase == .disconnected)
    #expect(await session.snapshot().error == nil)
}

@Test func deniedConnectionsStayStoppedAndManualReconnectHonorsRetryDelay() async throws {
    let first = ScriptedTransport(), second = ScriptedTransport()
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    await first.push(WireFrame(error: RPCError(code: -32001, message: "Try later",
        data: .object(["retry_after": .number(0.2)]))))
    try await waitUntil(session, .disconnected)
    await session.setConnectionAvailable(false); await session.setConnectionAvailable(true)
    #expect(await sockets.count == 1)
    await session.reconnect()
    #expect(await session.snapshot().phase == .reconnecting)
    #expect(await sockets.count == 1)
    try await waitUntil(session, .signIn)
    #expect(await sockets.count == 2)
    await session.stop()
}

@Test func concurrentSignInDoesNotReplaceInFlightAuthentication() async throws {
    let socket = ScriptedTransport()
    await socket.ignoreMethod("auth")
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    let first = Task { try await session.authenticate(scheme: "guest", fields: [:]) }
    try await eventually { await socket.sent.contains { $0.method == "auth" } }
    await #expect(throws: ClientError.self) { try await session.authenticate(scheme: "guest", fields: [:]) }
    #expect(await socket.sent.filter { $0.method == "auth" }.count == 1)
    await session.stop()
    await #expect(throws: ClientError.self) { try await first.value }
}

@Test(arguments: [8.0, 9.0, 10.0]) func reviewedProtocolVersionsAuthenticate(version: Double) async throws {
    let socket = ScriptedTransport(version: version)
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    #expect(await session.snapshot().phase == .ready)
    await session.stop()
}

@Test(arguments: [7.0, 12.0, 9.5, 10.5, 100.0]) func unreviewedVersionsContinueAuthenticating(version: Double) async throws {
    let socket = ScriptedTransport(version: version)
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    #expect(await session.snapshot().error == nil)
    #expect(ApronProtocol.compatibilityWarning(await session.snapshot().server["apron"]) != nil)
    try await session.authenticate(scheme: "guest", fields: [:])
    #expect(await session.snapshot().phase == .ready)
    #expect(await socket.closed == false)
    await session.stop()
}

@Test(arguments: [0.0, -1.0]) func invalidVersionsStillClose(version: Double) async throws {
    let socket = ScriptedTransport(version: version)
    let session = ApronSession(transportFactory: { socket })
    await session.start()
    try await eventually { await socket.closed }
    #expect(await session.snapshot().error == ClientError.unsupportedVersion.localizedDescription)
    #expect(await socket.sent.isEmpty)
    await session.stop()
}

@Test(arguments: [10.0, 11.0]) func externalCodeSignInAndTokenResume(version: Double) async throws {
    let first = ScriptedTransport(version: version, auth: ["external", "token"], authResults: [
        ["external": .object(["url": .string("https://chat.example/oauth/authorize?p=opaque"), "issuer": .string("https://id.example")])],
        ["you": .object(["user_id": .string("ada@example.com")]), "token": .string("resume-token")]
    ])
    let second = ScriptedTransport(version: version, auth: ["external", "token"])
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    #expect(try await session.beginExternalSignIn() == ExternalSignIn.Begin(
        url: URL(string: "https://chat.example/oauth/authorize?p=opaque")!, issuer: "https://id.example"))
    #expect(await session.snapshot().pendingSignIn == "external")
    #expect(await session.snapshot().you.isEmpty)
    let proposal = try #require(await first.sent.first)
    #expect(proposal.params?.string("scheme") == "external")
    #expect(Set(proposal.params?.keys ?? [:].keys) == ["scheme", "agent"])
    let redemption: JSONObject = ["code": .string("Hk41"), "code_verifier": .string("verifier"),
                                  "redirect_uri": .string("chat.sidetable.mac:/signed-in"), "client_id": .string("chat.sidetable.mac")]
    try await session.authenticate(scheme: "external", fields: redemption)
    #expect(await session.snapshot().phase == .ready)
    #expect(await session.snapshot().pendingSignIn == nil)
    #expect(await session.snapshot().you.string("user_id") == "ada@example.com")
    #expect(await first.sent.last?.params?.string("code") == "Hk41")
    #expect(await first.sent.last?.params?.string("code_verifier") == "verifier")
    await session.reconnect(); try await waitUntil(session, .ready)
    #expect(await second.sent.first?.params?.string("scheme") == "token")
    #expect(await second.sent.first?.params?.string("token") == "resume-token")
    await session.stop()
}

@Test func proposalsReplaceEachOtherAndDisconnectClearsCodeEntry() async throws {
    let socket = ScriptedTransport(version: 10, auth: ["external", "email", "token"], authResults: [
        ["external": .object(["url": .string("https://chat.example/login")])], [:],
        ["external": .object(["url": .string("javascript:alert(1)")])]
    ])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    _ = try await session.beginExternalSignIn()
    try await session.requestEmail("ada@example.com")
    #expect(await session.snapshot().pendingSignIn == "email")
    await #expect(throws: ClientError.self) { try await session.beginExternalSignIn() }
    #expect(await session.snapshot().pendingSignIn == nil)
    #expect(await session.snapshot().phase == .signIn)
    try await session.requestEmail("ada@example.com")
    await session.setConnectionAvailable(false)
    #expect(await session.snapshot().pendingSignIn == nil)
    #expect(await session.snapshot().phase == .suspended)
    await session.stop()
}

@Test(arguments: ["email", "external"])
func rejectedResumeTokenAllowsNewSignIn(scheme: String) async throws {
    let first = ScriptedTransport(version: 10, auth: ["token"], authResults: [
        ["you": .object(["user_id": .string("ada")]), "token": .string("expired-token")]
    ])
    let second = ScriptedTransport(version: 10, auth: ["token", scheme])
    await second.ignoreMethod("auth")
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "token", fields: ["token": .string("original-token")])
    await session.reconnect()
    try await eventually { await second.sent.count == 1 }
    let resume = try #require(await second.sent.last)
    await second.push(WireFrame(id: resume.id, error: RPCError(code: -32001, message: "Expired token")))
    try await waitUntil(session, .signIn)
    #expect(await session.snapshot().you.string("user_id") == "ada")
    let proposal = Task {
        if scheme == "email" { try await session.requestEmail("ada@example.com") }
        else { _ = try await session.beginExternalSignIn() }
    }
    try await eventually { await second.sent.count == 2 }
    let request = try #require(await second.sent.last)
    #expect(request.params?.string("scheme") == scheme)
    await second.push(WireFrame(id: request.id, result: ["external": .object(["url": .string("https://chat.example/login")])]))
    try await proposal.value
    #expect(await session.snapshot().pendingSignIn == scheme)
    await session.stop()
}

@Test func failedAuthenticatedBootstrapReconnectsInsteadOfOfferingSignIn() async throws {
    let first = ScriptedTransport(capabilities: ["rooms"])
    await first.failNextListing(after: 0)
    let second = ScriptedTransport()
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    await #expect(throws: RoomListingLimited.self) { try await session.authenticate(scheme: "guest", fields: [:]) }
    #expect(await session.snapshot().phase == .reconnecting)
    #expect(await first.closed)
    await session.stop()
}

@Test func disconnectedProposalCannotOpenPageOrReplaceNewState() async throws {
    let first = ScriptedTransport(version: 10, auth: ["external", "token"])
    await first.ignoreMethod("auth")
    let second = ScriptedTransport(version: 10, auth: ["external", "token"])
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    let proposal = Task { try await session.beginExternalSignIn() }
    try await eventually { await first.sent.count == 1 }
    await #expect(throws: ClientError.self) { try await session.requestEmail("ada@example.com") }
    await session.reconnect()
    await #expect(throws: ClientError.self) { try await proposal.value }
    try await waitUntil(session, .signIn)
    #expect(await session.snapshot().pendingSignIn == nil)
    #expect(await second.sent.isEmpty)
    await session.stop()
}

@Test func failedCodeCanBeRetriedWithoutCreatingAnotherProposal() async throws {
    let socket = ScriptedTransport(version: 10, auth: ["external", "token"], authResults: [["external": .object(["url": .string("https://chat.example/login")])]])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    _ = try await session.beginExternalSignIn()
    await socket.ignoreMethod("auth")
    let approval = Task { try await session.authenticate(scheme: "external", fields: ["code": .string("wrong")]) }
    try await eventually { await socket.sent.count == 2 }
    let request = try #require(await socket.sent.last)
    await socket.push(WireFrame(id: request.id, error: RPCError(code: -32001, message: "Invalid code")))
    await #expect(throws: RPCError.self) { try await approval.value }
    #expect(await session.snapshot().phase == .signIn)
    #expect(await session.snapshot().pendingSignIn == "external")
    let retry = Task { try await session.authenticate(scheme: "external", fields: ["code": .string("correct")]) }
    try await eventually { await socket.sent.count == 3 }
    let retried = try #require(await socket.sent.last)
    await socket.push(WireFrame(id: retried.id, result: ["you": .object(["user_id": .string("ada")]), "token": .string("resume")]))
    try await retry.value
    #expect(await session.snapshot().phase == .ready)
    #expect(await session.snapshot().pendingSignIn == nil)
    await session.stop()
}

@Test func externalSignInRequiresAdvertisedV10Scheme() async throws {
    for socket in [ScriptedTransport(version: 9, auth: ["external"]), ScriptedTransport(version: 10)] {
        let session = ApronSession(transportFactory: { socket })
        await session.start(); try await waitUntil(session, .signIn)
        await #expect(throws: ClientError.self) { try await session.beginExternalSignIn() }
        #expect(await socket.sent.isEmpty)
        await session.stop()
    }
}

@Test func reconnectReplacesTransientNoticesAndPreservesMessages() async throws {
    let first = ScriptedTransport(), second = ScriptedTransport()
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    let welcome = WireFrame(method: "message", params: [
        "from": .object(["user_id": .string("~private")]),
        "body": .object(["text": .string("Welcome. Guests can read.")])
    ])
    await first.push(welcome)
    await first.push(WireFrame(method: "message", params: [
        "message_id": .string("100"), "log_id": .string("100"), "room_id": .string("general"),
        "from": .object(["user_id": .string("other")]), "body": .object(["text": .string("Keep this message")])
    ]))
    try await eventually { await session.snapshot().store.messages["100"] != nil }
    #expect(await session.snapshot().store.notices.count == 1)
    // Sent as the connection settles, it is the server's greeting.
    #expect(await session.snapshot().store.notices.first?.greeting == true)
    await session.reconnect(); try await waitUntil(session, .ready)
    #expect(await session.snapshot().store.notices.isEmpty)
    #expect(await session.snapshot().store.messages["100"] != nil)
    await second.push(welcome)
    try await eventually { await session.snapshot().store.notices.count == 1 }
    // Repeated command output on the same connection remains distinct.
    await second.push(welcome)
    try await eventually { await session.snapshot().store.notices.count == 2 }
    await session.stop()
}

@Test func threadRepliesLoadWithoutListingsAndRefreshOnReopen() async throws {
    let reply: JSONObject = ["message_id": .string("150"), "log_id": .string("150"), "room_id": .string("thread"),
                            "from": .object(["user_id": .string("other")]), "body": .object(["text": .string("First reply")])]
    var newer = reply
    newer["message_id"] = .string("250"); newer["log_id"] = .string("250")
    let socket = ScriptedTransport(capabilities: ["rooms", "history"], pages: [
        ["latest_log_id": .string("100"), "history_log_id": .string("100"), "more": .bool(false)],
        ["latest_log_id": .string("200"), "history_log_id": .string("100"), "first_log_id": .string("100"), "last_log_id": .string("200"), "messages": .array([.object(reply)]), "more": .bool(false)],
        ["latest_log_id": .string("300"), "history_log_id": .string("100"), "first_log_id": .string("250"), "last_log_id": .string("250"), "messages": .array([.object(newer)]), "more": .bool(false)]
    ])
    let session = ApronSession(transportFactory: { socket }, requestTimeout: .milliseconds(50))
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await socket.push(WireFrame(method: "room_update", params: ["updated": .array([.object([
        "room_id": .string("thread"), "parent_room_id": .string("general"), "log_id": .string("100")
    ])])]))
    try await eventually { await session.snapshot().store.rooms["thread"] != nil }
    // Any extra room listing would time out, just as a rate-limited server can reject it.
    await socket.ignoreMethod("room_list")
    try await session.loadRoom("thread")
    #expect(await session.snapshot().store.timeline("thread").count == 1)
    try await session.loadRoom("thread")
    #expect(await session.snapshot().store.timeline("thread").count == 2)
    #expect(await session.snapshot().store.joined.contains("thread") == false)
    let sent = await socket.sent
    #expect(sent.filter { $0.method == "room_list" }.count == 1)
    #expect(sent.allSatisfy { $0.method != "room_join" })
    #expect(sent.last?.params?.string("after") == "201")
    await session.stop()
}

@Test func roomListCooldownBlocksRequestsButKeepsHistoryAvailableAndExpires() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms", "history"])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await socket.failNextListing(after: 0.15)
    try await session.loadRoom("general")
    #expect(await session.snapshot().phase == .ready)
    #expect(await session.snapshot().roomListingRetryAt != nil)
    let listings = await socket.sent.filter { $0.method == "room_list" }.count
    let histories = await socket.sent.filter { $0.method == "history" }.count
    do {
        _ = try await session.perform("room_list", params: ["filter": .string("all")])
        Issue.record("Expected cooldown")
    } catch let error as RoomListingLimited {
        #expect(error.localizedDescription.contains("room and member"))
        #expect(error.localizedDescription.contains("seconds"))
    }
    try await session.loadRoom("general")
    #expect(await socket.sent.filter { $0.method == "room_list" }.count == listings)
    #expect(await socket.sent.filter { $0.method == "history" }.count == histories)
    try await session.loadRoom("general", trigger: .refresh)
    #expect(await socket.sent.filter { $0.method == "history" }.count > histories)
    try await Task.sleep(for: .milliseconds(180))
    _ = try await session.perform("room_list", params: ["filter": .string("all")])
    #expect(await socket.sent.filter { $0.method == "room_list" }.count == listings + 1)
    await session.stop()
}

@Test func identicalRoomListingsShareRequestAndRecentMetadataIsReused() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms"])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await socket.ignoreMethod("room_list")
    let params: JSONObject = ["room_id": .string("general"), "members": .bool(true)]
    let first = Task { try await session.perform("room_list", params: params) }
    let second = Task { try await session.perform("room_list", params: params) }
    try await eventually { await socket.sent.filter { $0.method == "room_list" }.count == 2 }
    try await Task.sleep(for: .milliseconds(20))
    #expect(await socket.sent.filter { $0.method == "room_list" }.count == 2)
    let request = try #require(await socket.sent.last)
    let result: JSONObject = ["joined": .array([.object(["room_id": .string("general"), "log_id": .string("100"),
        "members": .array([.object(["user_id": .string("ada")])])])])]
    await socket.push(WireFrame(id: request.id, result: result))
    #expect(try await first.value == result)
    #expect(try await second.value == result)
    let load = Task { try await session.loadRoom("general") }
    try await eventually { await socket.sent.filter { $0.method == "room_list" }.count == 3 }
    let threads = try #require(await socket.sent.last)
    #expect(threads.params?.string("parent_room_id") == "general")
    await socket.push(WireFrame(id: threads.id, result: ["joined": .array([]), "not_joined": .array([])]))
    try await load.value
    try await session.loadRoom("general")
    #expect(await socket.sent.filter { $0.method == "room_list" }.count == 3)
    #expect(await session.snapshot().store.members["general"] == ["ada"])
    await session.stop()
}

@Test func listingCooldownSurvivesReconnectForSameAccount() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms"])
    let next = ScriptedTransport(capabilities: ["rooms"])
    let factory = TransportSequence([socket, next])
    let session = ApronSession(transportFactory: { await factory.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await socket.failNextListing(after: 0.2)
    await #expect(throws: RoomListingLimited.self) { try await session.perform("room_list", params: [:]) }
    await session.reconnect()
    try await waitUntil(session, .recovering)
    #expect(await next.sent.allSatisfy { $0.method != "room_list" })
    try await waitUntil(session, .ready)
    #expect(await next.sent.filter { $0.method == "room_list" }.count == 1)
    await session.stop()
}

private func seedMessage(_ id: String, log: String? = nil, text: String) -> JSONObject {
    ["message_id": .string(id), "log_id": .string(log ?? id), "room_id": .string("general"),
     "from": .object(["user_id": .string("ben")]), "body": .object(["text": .string(text)])]
}

private func savedGeneral(account: String = "ada") -> HistorySeed {
    HistorySeed(account: account, streams: ["general": .init(checkpoint: 150, lowerBound: 100, before: 120)],
                rooms: [["room_id": .string("general"), "log_id": .string("100")]], joined: ["general"], users: [],
                messages: [seedMessage("120", text: "old"), seedMessage("150", text: "edit me")],
                reactions: [.init(message: "150", user: "ben", record: ["log_id": .string("150"), "from": .object(["user_id": .string("ben")]), "emojis": .array([.string("👍")]), "room_id": .string("general")])])
}

private func exportFixture(roomCount: Int, messagesPerRoom: Int, combined: Bool = false, unknownReaction: Bool = false) async throws -> ApronSession {
    let rooms: [JSONObject] = (0..<roomCount).map { ["room_id": .string("room-\($0)"), "log_id": .string("1")] }
    let ids = rooms.compactMap { $0.string("room_id") }
    let streams = Dictionary(uniqueKeysWithValues: (combined ? [""] : ids).map {
        ($0, HistorySeed.Stream(checkpoint: 1_000_000, lowerBound: 1, before: nil))
    })
    var messages: [JSONObject] = []
    var reactions: [HistorySeed.Reaction] = []
    for (index, room) in ids.enumerated() {
        for offset in 1...messagesPerRoom {
            let id = String(index * messagesPerRoom + offset)
            messages.append(["message_id": .string(id), "log_id": .string(id), "room_id": .string(room),
                             "from": .object(["user_id": .string("ada")]), "body": .object(["text": .string("Message")])])
        }
        reactions.append(.init(message: String(index * messagesPerRoom + 1), user: "ben",
                               record: ["log_id": .string("900000"), "room_id": .string(room), "emojis": .array([])]))
    }
    if unknownReaction {
        reactions.append(.init(message: "999999", user: "ben", record: ["log_id": .string("950000"), "emojis": .array([])]))
    }
    let socket = ScriptedTransport(capabilities: combined ? [] : ["rooms"])
    await socket.setListing(["joined": .array(rooms.map(JSONValue.object))])
    let session = ApronSession(transportFactory: { socket })
    await session.restore(HistorySeed(account: "ada", streams: streams, rooms: rooms, joined: ids,
                                      users: [], messages: messages, reactions: reactions))
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    return session
}

@Test(arguments: [false, true], [false, true])
func historyExportKeepsRoomAndCombinedLimitsAndDroppedReactionCursors(combined: Bool, unknownReaction: Bool) async throws {
    let session = try await exportFixture(roomCount: 3, messagesPerRoom: 4, combined: combined, unknownReaction: unknownReaction)
    let seed = try #require(await session.exportHistory(maxMessages: 2))
    #expect(seed.messages.count == (combined ? 2 : 6))
    #expect(Set(seed.messages.compactMap { $0.string("message_id") }) == (combined ? ["11", "12"] : ["3", "4", "7", "8", "11", "12"]))
    #expect(seed.reactions.isEmpty)
    #expect(seed.streams.values.allSatisfy { $0.before == (unknownReaction ? 950_000 : 900_000) && $0.checkpoint == 1_000_000 })
    await session.stop()
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["SIDETABLE_HISTORY_BENCHMARK"] == "1"))
func benchmarkManyRoomHistoryExport() async throws {
    let session = try await exportFixture(roomCount: 100, messagesPerRoom: 200)
    let start = ContinuousClock.now
    for _ in 0..<10 {
        let seed = try #require(await session.exportHistory(maxMessages: 100))
        #expect(seed.messages.count == 10_000 && seed.streams.count == 100)
    }
    print("HISTORY EXPORT: 10 exports, 100 rooms, 20000 messages: \(start.duration(to: .now))")
    await session.stop()
}

@Test func restoredHistoryBackfillsOnlyEntriesAfterItsCheckpoint() async throws {
    let gap: JSONObject = ["latest_log_id": .string("200"), "history_log_id": .string("100"), "more": .bool(false),
                           "first_log_id": .string("151"), "last_log_id": .string("180"),
                           "messages": .array([.object(seedMessage("150", log: "170", text: "edited")), .object(seedMessage("180", text: "new"))])]
    let socket = ScriptedTransport(capabilities: ["rooms", "history"], pages: [gap])
    let session = ApronSession(transportFactory: { socket })
    await session.restore(savedGeneral())
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    let requests = await socket.sent.filter { $0.method == "history" }
    #expect(requests.count == 1)
    #expect(requests.first?.params?.string("after") == "151")
    let store = await session.snapshot().store
    #expect(store.messages["120"]?.object("body").string("text") == "old")
    #expect(store.messages["150"]?.object("body").string("text") == "edited")
    #expect(store.messages["180"] != nil)
    #expect(store.reactionSummary("150") == ["👍": ["ben"]])
    #expect(await session.snapshot().roomHistory("general")?.before == 120)
    // Saving again keeps the newest log positions and pages back to the rest.
    let trimmed = try #require(await session.exportHistory(maxMessages: 2))
    #expect(Set(trimmed.messages.compactMap { $0.string("message_id") }) == ["150", "180"])
    #expect(trimmed.streams["general"] == .init(checkpoint: 200, lowerBound: 100, before: 120))
    #expect(trimmed.reactions.map(\.message) == ["150"])
    let all = try #require(await session.exportHistory(maxMessages: 10))
    #expect(all.messages.count == 3 && all.streams["general"]?.before == 120)
    await session.stop()
}

@Test func restoredHistoryIsDiscardedForAnotherAccount() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms", "history"], authResults: [["you": .object(["user_id": .string("ben")])]])
    let session = ApronSession(transportFactory: { socket })
    await session.restore(savedGeneral(account: "ada"))
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    #expect(await session.snapshot().store.messages.isEmpty)
    #expect(await socket.sent.filter { $0.method == "history" }.allSatisfy { $0.params?["after"] == nil })
    await session.stop()
}

@Test(arguments: [false, true])
func trimmedHistoryReloadsNewerReactionsAndRemovals(removed: Bool) async throws {
    let record: JSONObject = ["log_id": .string("400"), "room_id": .string("general"),
        "from": .object(["user_id": .string("ben")]), "emojis": .array(removed ? [] : [.string("👍")])]
    let seed = HistorySeed(account: "ada", streams: ["general": .init(checkpoint: 500, lowerBound: 100, before: nil)],
        rooms: [["room_id": .string("general")]], joined: ["general"], users: [],
        messages: [seedMessage("100", text: "older"), seedMessage("200", text: "newer")],
        reactions: [.init(message: "100", user: "ben", record: record)])
    let empty: JSONObject = ["latest_log_id": .string("500"), "history_log_id": .string("100"), "more": .bool(false)]
    let first = ScriptedTransport(capabilities: ["rooms", "history"], pages: [empty])
    let original = ApronSession(transportFactory: { first })
    await original.restore(seed); await original.start(); try await waitUntil(original, .signIn)
    try await original.authenticate(scheme: "guest", fields: [:])
    let trimmed = try #require(await original.exportHistory(maxMessages: 1))
    #expect(trimmed.messages.compactMap { $0.string("message_id") } == ["200"])
    #expect(trimmed.streams["general"]?.before == 400)
    await original.stop()

    func reaction(_ log: String, _ emojis: [JSONValue]) -> JSONValue {
        .object(["message_id": .string("100"), "log_id": .string(log), "room_id": .string("general"),
            "reactions": .array([.object(["from": .object(["user_id": .string("ben")]), "emojis": .array(emojis)])])])
    }
    let second = ScriptedTransport(capabilities: ["rooms", "history"], pages: [empty,
        ["latest_log_id": .string("500"), "history_log_id": .string("100"), "more": .bool(true),
         "first_log_id": .string("400"), "last_log_id": .string("400"),
         "reactions": .array([reaction("400", removed ? [] : [.string("👍")])])],
        ["latest_log_id": .string("500"), "history_log_id": .string("100"), "more": .bool(false),
         "first_log_id": .string("100"), "last_log_id": .string("300"),
         "messages": .array([.object(seedMessage("100", text: "older"))]),
         "reactions": .array([reaction("300", [.string("👎")])])]
    ])
    let restored = ApronSession(transportFactory: { second })
    await restored.restore(trimmed); await restored.start(); try await waitUntil(restored, .signIn)
    try await restored.authenticate(scheme: "guest", fields: [:])
    try await restored.loadOlderHistory("general")
    try await restored.loadOlderHistory("general")
    let requests = await second.sent.filter { $0.method == "history" }
    #expect(requests[0].params?.string("after") == "501")
    #expect(requests[1].params?.string("before") == "400")
    #expect(requests[2].params?.string("before") == "399")
    #expect(await restored.snapshot().store.messages["100"] != nil)
    #expect(await restored.snapshot().store.reactionSummary("100") == (removed ? [:] : ["👍": ["ben"]]))
    await restored.stop()
}

@Test func longRecoveryGapFallsBackToRecentHistory() async throws {
    let first: JSONObject = ["latest_log_id": .string("900"), "history_log_id": .string("100"), "more": .bool(true),
                             "first_log_id": .string("151"), "last_log_id": .string("350"),
                             "messages": .array([.object(seedMessage("300", text: "middle of the gap"))])]
    let recent: JSONObject = ["latest_log_id": .string("900"), "history_log_id": .string("100"), "more": .bool(true),
                              "first_log_id": .string("850"), "last_log_id": .string("900"),
                              "messages": .array([.object(seedMessage("900", text: "latest"))])]
    let socket = ScriptedTransport(capabilities: ["rooms", "history"], pages: [first, recent])
    let session = ApronSession(transportFactory: { socket })
    await session.setRecoveryPageLimit(1)
    await session.restore(savedGeneral())
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    let requests = await socket.sent.filter { $0.method == "history" }
    #expect(requests.count == 2)
    #expect(requests.last?.params?["after"] == nil)
    let snapshot = await session.snapshot()
    #expect(snapshot.store.messages.keys.sorted() == ["900"])
    #expect(snapshot.roomHistory("general")?.before == 849)
    await session.stop()
}

@Test func roomlessCommandRepliesBelongToTheCommandsRoom() async throws {
    let socket = ScriptedTransport()
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await socket.ignoreMethod("command")
    let notice = WireFrame(method: "message", params: [
        "from": .object(["user_id": .string("~private")]), "body": .object(["text": .string("Commands: /help")])
    ])
    let command = Task { try await session.perform("command", params: ["room_id": .string("random"), "body": .object(["text": .string("/help")])], id: "c1") }
    try await eventually { await socket.sent.contains { $0.id == "c1" } }
    await socket.push(notice)
    await socket.push(WireFrame(id: "c1", result: [:]))
    _ = try await command.value
    // Unrelated private notices without a room stay room-less.
    await socket.push(notice)
    try await eventually { await session.snapshot().store.notices.count == 2 }
    #expect(await session.snapshot().store.notices.map { $0.record.string("room_id") } == ["random", nil])
    await session.stop()
}

@Test func roomlessRepliesFollowCommandOrderAndClearOnReconnect() async throws {
    let first = ScriptedTransport(), second = ScriptedTransport()
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await first.ignoreMethod("command")
    func reply(_ text: String) -> WireFrame {
        WireFrame(method: "message", params: ["from": .object(["user_id": .string("~private")]), "body": .object(["text": .string(text)])])
    }
    let help = Task { try await session.perform("command", params: ["room_id": .string("random"), "body": .object(["text": .string("/help")])], id: "c1") }
    try await eventually { await first.sent.contains { $0.id == "c1" } }
    let who = Task { try await session.perform("command", params: ["room_id": .string("general"), "body": .object(["text": .string("/who")])], id: "c2") }
    try await eventually { await first.sent.contains { $0.id == "c2" } }
    // Results return in request order, so the first reply answers the oldest command.
    await first.push(reply("help text"))
    await first.push(WireFrame(id: "c1", result: [:]))
    _ = try await help.value
    try await eventually { await session.snapshot().store.notices.count == 1 }
    #expect(await session.snapshot().store.notices.first?.record.string("room_id") == "random")
    // A dropped connection forgets in-flight commands before the server's new welcome.
    await session.reconnect(); try await waitUntil(session, .ready)
    await second.push(reply("Welcome back"))
    try await eventually { await session.snapshot().store.notices.count == 1 }
    #expect(await session.snapshot().store.notices.first?.record.string("room_id") == nil)
    _ = try? await who.value
    await session.stop()
}

/// Protocol #99 gives history without room_id a server-wide meaning that servers
/// may reject. Room-capable servers are always asked per room; only servers without
/// rooms, which have a single log, receive the room-less form.
@Test func historyScopeFollowsTheRoomsCapability() async throws {
    let rooms = ScriptedTransport(capabilities: ["rooms", "history"])
    let roomSession = ApronSession(transportFactory: { rooms })
    await roomSession.start(); try await waitUntil(roomSession, .signIn)
    try await roomSession.authenticate(scheme: "guest", fields: [:])
    let scoped = await rooms.sent.filter { $0.method == "history" }
    #expect(!scoped.isEmpty && scoped.allSatisfy { $0.params?.string("room_id") == "general" })
    await roomSession.stop()

    let minimal = ScriptedTransport(capabilities: ["history"])
    let minimalSession = ApronSession(transportFactory: { minimal })
    await minimalSession.start(); try await waitUntil(minimalSession, .signIn)
    try await minimalSession.authenticate(scheme: "guest", fields: [:])
    let unscoped = await minimal.sent.filter { $0.method == "history" }
    #expect(!unscoped.isEmpty && unscoped.allSatisfy { $0.params?["room_id"] == nil })
    await minimalSession.stop()
}

@Test func slowConsumersKeepOnlyBoundaryAndLatestSnapshotsWithoutLosingEvents() async throws {
    let buffer = SessionEventBuffer()
    var snapshot = SessionSnapshot()
    snapshot.phase = .ready
    snapshot.you = ["user_id": .string("ada")]
    buffer.yield(.token("test-token", "ada"))
    buffer.yield(.snapshot(snapshot))
    for index in 1...1000 {
        let record: JSONObject = ["message_id": .string(String(index)), "room_id": .string("general")]
        snapshot.store.messages[String(index)] = record
        buffer.yield(.incoming(record))
        buffer.yield(.avatarChanged(String(index)))
        buffer.yield(.snapshot(snapshot))
    }
    snapshot.phase = .disconnected
    buffer.yield(.snapshot(snapshot))
    var snapshots: [SessionSnapshot] = []
    var incoming: [String] = [], avatars: [String] = [], tokens: [String] = []
    while let event = await buffer.next() {
        switch event {
        case .snapshot(let value):
            snapshots.append(value)
            if value.store.messages.count == 1000 { #expect(incoming.count == 1000 && avatars.count == 1000) }
        case .incoming(let value): incoming.append(try #require(value.string("message_id")))
        case .avatarChanged(let value): avatars.append(value)
        case .token(let value, let account): tokens.append(value); #expect(account == "ada")
        case .readCursor: break
        }
        if case .snapshot(let value) = event, value.phase == .disconnected { break }
    }
    #expect(snapshots.map { $0.store.messages.count } == [0, 1000, 1000])
    #expect(incoming == (1...1000).map(String.init))
    #expect(avatars == incoming)
    #expect(tokens == ["test-token"])
    buffer.cancel()
    #expect(await buffer.next() == nil)
}

@Test func snapshotCoalescingPreservesAccountTransitionsAndCancellation() async throws {
    let buffer = SessionEventBuffer()
    var snapshot = SessionSnapshot()
    snapshot.phase = .ready
    for account in ["ada", "ben"] {
        snapshot.you = ["user_id": .string(account)]
        buffer.yield(.snapshot(snapshot))
    }
    for account in ["ada", "ben"] {
        guard case .snapshot(let value) = await buffer.next() else { Issue.record("Missing account boundary"); return }
        #expect(value.you.string("user_id") == account)
    }
    let stream = AsyncStream(unfolding: { await buffer.next() }, onCancel: { buffer.cancel() })
    let consumer = Task { for await _ in stream {} }
    consumer.cancel()
    await consumer.value
    buffer.yield(.snapshot(snapshot))
    #expect(await buffer.next() == nil)
}

@Test func unusedInboundActivityDoesNotPublishButOutboundActivityStillSends() async throws {
    let socket = ScriptedTransport(capabilities: ["activity"])
    let session = ApronSession(transportFactory: { socket })
    await session.start()
    try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    for index in 0..<100 {
        await socket.push(WireFrame(method: "activity", params: ["room_id": .string("general"),
            "from": .object(["user_id": .string("user-\(index)")]), "typing": .number(15)]))
    }
    // This reply follows all queued activity frames, without timer assumptions.
    _ = try await session.perform("test-barrier", params: [:])
    await session.activity(room: "general", fields: ["typing": .number(15)])
    await session.activity(room: "general", fields: ["read_message_id": .string("100")])
    let outgoing = await socket.sent.filter { $0.method == "activity" }
    #expect(outgoing.count == 2)
    #expect(outgoing.first?.params == ["room_id": .string("general"), "typing": .number(15)])
    #expect(outgoing.last?.params == ["room_id": .string("general"), "read_message_id": .string("100")])
    await session.stop()
    var readySnapshots = 0
    for await event in session.events {
        if case .snapshot(let snapshot) = event {
            if snapshot.phase == .ready { readySnapshots += 1 }
            if snapshot.phase == .disconnected { break }
        }
    }
    #expect(readySnapshots == 1) // Only sign-in completion; none from activity.
}

@Test func replacementServerFramesUpdateMetadataAndPermissionsWithoutDroppingMessages() async throws {
    let socket = ScriptedTransport(capabilities: ["ext:permissions"], authResults: [["you": .object([
        "user_id": .string("ada"), "ext": .object(["permissions": .object(["write": .bool(false)])])])]])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    #expect(await session.snapshot().readOnly)
    do { _ = try await session.perform("message", params: [:]); Issue.record("Read-only request was sent") }
    catch let error as RPCError { #expect(error.code == -32001) }
    _ = try await session.perform("command", params: ["body": .object(["text": .string("/help")])])
    #expect(await socket.sent.filter { $0.method == "message" }.isEmpty)
    await socket.push(WireFrame(method: "message", params: ["message_id": .string("300"), "log_id": .string("300"), "room_id": .string(""), "from": .object(["user_id": .string("bob")]), "body": .object(["text": .string("kept")])]))
    await socket.push(WireFrame(method: "server", params: ["apron": .number(9), "title": .string("Team"), "avatar": .string("https://chat.example/a.png"), "description": .string("**Hello**")]))
    try await eventually { await session.snapshot().server.string("title") == "Team" }
    #expect(await session.snapshot().store.messages["300"] != nil)
    #expect(await session.snapshot().readOnly == false)
    await socket.push(WireFrame(method: "server", params: ["apron": .number(9)]))
    try await eventually { await session.snapshot().server.string("title") == nil }
    #expect(await session.snapshot().server.string("avatar") == nil)
    #expect(await session.snapshot().server.string("description") == nil)
    #expect(await session.snapshot().store.messages["300"] != nil)
    await session.stop()
}

extension ScriptedTransport {
    /// The server closing the socket, as servers do with idle unauthenticated ones.
    func serverClose() { closed = true; receiver?.resume(throwing: ClientError.disconnected); receiver = nil }
}

@Test func idleSignInDoesNotPingOrReconnectUntilTheUserSignsIn() async throws {
    let first = ScriptedTransport(), second = ScriptedTransport()
    await first.push(WireFrame(method: "server", params: ["apron": .number(9), "auth": .array([.string("guest")]), "ping": .number(1)]))
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await Task.sleep(for: .milliseconds(1300))
    #expect(await first.sent.allSatisfy { $0.method != "ping" })

    await first.serverClose()
    try await Task.sleep(for: .milliseconds(1200))
    let idle = await session.snapshot()
    #expect(idle.phase == .signIn && idle.error == nil && !idle.server.isEmpty)
    #expect(await sockets.count == 1)

    try await session.authenticate(scheme: "guest", fields: [:])
    #expect(await sockets.count == 2)
    #expect(await second.sent.contains { $0.method == "auth" })
    try await waitUntil(session, .ready)
    await session.stop()
}

@Test func losingAPendingCodeAtSignInAsksForANewOne() async throws {
    let first = ScriptedTransport(auth: ["email"]), second = ScriptedTransport(auth: ["email"])
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.requestEmail("ada@example.com")
    #expect(await session.snapshot().pendingSignIn == "email")
    await first.serverClose()
    try await eventually { await session.snapshot().error != nil }
    let snapshot = await session.snapshot()
    #expect(snapshot.phase == .signIn && snapshot.pendingSignIn == nil)
    #expect(await sockets.count == 1)
    try await session.requestEmail("ada@example.com")
    #expect(await sockets.count == 2)
    #expect(await session.snapshot().pendingSignIn == "email")
    await session.stop()
}

@Test func pendingRequestCancellationAndDisconnectCompleteOnlyTheirOwnCallers() async throws {
    let socket = ScriptedTransport()
    await socket.ignoreMethod("held")
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    let cancelled = Task { try await session.request("held", id: "cancelled") }
    let remaining = Task { try await session.request("held", id: "remaining") }
    try await eventually { await socket.sent.filter { $0.method == "held" }.count == 2 }
    await #expect(throws: ClientError.self) { try await session.request("held", id: "remaining") }
    cancelled.cancel()
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    // A late response for the cancelled request cannot complete the other caller.
    await socket.push(WireFrame(id: "cancelled", result: ["wrong": .bool(true)]))
    await socket.push(WireFrame(id: "remaining", result: ["ok": .bool(true)]))
    #expect(try await remaining.value == ["ok": .bool(true)])
    let disconnected = Task { try await session.request("held", id: "disconnected") }
    try await eventually { await socket.sent.contains { $0.id == "disconnected" } }
    await session.stop()
    await #expect(throws: ClientError.self) { try await disconnected.value }
}

@Test func explicitSignInAfterIdleCloseDoesNotRaceRetainedToken() async throws {
    let first = ScriptedTransport(auth: ["token", "guest"], authResults: [
        ["you": .object(["user_id": .string("ada")]), "token": .string("retained-token")]
    ])
    let second = ScriptedTransport(auth: ["token", "guest"])
    await second.ignoreMethod("auth")
    let third = ScriptedTransport(auth: ["token", "guest"])
    let sockets = TransportSequence([first, second, third])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await session.reconnect()
    try await eventually { await second.sent.contains { $0.method == "auth" } }
    let automatic = try #require(await second.sent.last { $0.method == "auth" })
    await second.push(WireFrame(id: automatic.id, error: RPCError(code: -32001, message: "Expired token")))
    try await waitUntil(session, .signIn)
    await second.serverClose()
    try await eventually { await session.snapshot().error == nil }
    try await session.authenticate(scheme: "guest", fields: ["name": .string("New guest")])
    #expect(await session.snapshot().phase == .ready)
    let requests = await third.sent.filter { $0.method == "auth" }
    #expect(requests.count == 1)
    #expect(requests.first?.params?.string("scheme") == "guest")
    await session.stop()
}

@Test(arguments: ["guest", "email", "external"]) func idleSignInRespectsServerRetryDelay(scheme: String) async throws {
    let first = ScriptedTransport(version: 10, auth: [scheme])
    let response: JSONObject = scheme == "guest" ? ["you": .object(["user_id": .string("ada")])]
        : scheme == "external" ? ["external": .object(["url": .string("https://example.com/login")])] : [:]
    let second = ScriptedTransport(version: 10, auth: [scheme], authResults: [response])
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    await first.push(WireFrame(error: RPCError(code: -32002, message: "Try later",
        data: .object(["retry_after": .number(0.25)]))))
    try await eventually { await first.closed }
    let attempt = Task {
        switch scheme {
        case "email": try await session.requestEmail("ada@example.com")
        case "external": _ = try await session.beginExternalSignIn()
        default: try await session.authenticate(scheme: scheme, fields: [:])
        }
    }
    try await Task.sleep(for: .milliseconds(50))
    #expect(await sockets.count == 1)
    try await attempt.value
    #expect(await sockets.count == 2)
    #expect(await second.sent.filter { $0.method == "auth" }.count == 1)
    await session.stop()
}

private final class DiagnosticCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [SessionDiagnostic] = []
    func record(_ event: SessionDiagnostic) { lock.withLock { events.append(event) } }
    func snapshot() -> [SessionDiagnostic] { lock.withLock { events } }
}

@Test func diagnosticsTraceReadRequestsAndCooldownsWithoutAuthenticationPayloads() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms", "history"])
    let session = ApronSession(transportFactory: { socket })
    let capture = DiagnosticCapture()
    await session.setDiagnostics { capture.record($0) }
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: ["name": .string("private-name")])
    await socket.failNextListing(after: 30)
    try await session.loadRoom("general", trigger: .refresh)
    try await session.loadRoom("general", trigger: .link)
    let events = capture.snapshot()
    #expect(events.allSatisfy { ["history", "room_list"].contains($0.method) })
    #expect(events.contains { $0.trigger == .bootstrap && $0.event == .succeeded })
    #expect(events.contains { $0.trigger == .refresh && $0.event == .failed && $0.errorCode == -32002 && $0.retryAfter == 30 })
    #expect(events.contains { $0.trigger == .link && $0.event == .cooldown })
    for event in events where event.event == .started {
        #expect(events.contains { $0.request == event.request && [.succeeded, .failed].contains($0.event) && ($0.milliseconds ?? -1) >= 0 })
    }
    await session.stop()
}

private func liveRoom(_ id: String, parent: String? = nil) -> JSONValue {
    var room: JSONObject = ["room_id": .string(id), "log_id": .string("100"),
                            "members": .array([.object(["user_id": .string("ada")])])]
    if let parent { room["parent_room_id"] = .string(parent) }
    return .object(room)
}

@Test func switchingJoinedRoomsUsesLiveStateWithoutReadRequests() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms", "history"])
    await socket.setListing(["joined": .array([liveRoom("general"), liveRoom("other")])])
    let session = ApronSession(transportFactory: { socket })
    let capture = DiagnosticCapture()
    await session.setDiagnostics { capture.record($0) }
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    #expect(await socket.sent.filter { $0.method == "history" }.count == 2)
    // The first visit discovers threads. Members and history came from bootstrap.
    try await session.loadRoom("general")
    try await session.loadRoom("other")
    let requests = await socket.sent.count
    await socket.push(WireFrame(method: "message", params: seedMessage("250", text: "While away")))
    await socket.push(WireFrame(method: "room_update", params: [
        "memberships": .array([.object(["room_id": .string("general"), "log_id": .string("260"),
            "members": .array([.object(["user": .object(["user_id": .string("ben")]), "joined": .bool(true)])])])]),
        "updated": .array([liveRoom("new-thread", parent: "general")])
    ]))
    try await eventually { await session.snapshot().store.members["general"]?.contains("ben") == true }
    for room in ["general", "other", "general"] { try await session.loadRoom(room) }
    let snapshot = await session.snapshot()
    #expect(snapshot.store.messages["250"]?.object("body").string("text") == "While away")
    #expect(snapshot.store.rooms["new-thread"] != nil)
    #expect(await socket.sent.count == requests)
    #expect(capture.snapshot().contains { $0.method == "history" && $0.event == .cached && $0.trigger == .roomOpen })
    // Explicit refresh bypasses both history and metadata reuse.
    try await session.loadRoom("general", trigger: .refresh)
    let refreshed = await socket.sent
    #expect(refreshed.filter { $0.method == "history" }.count == 3)
    #expect(refreshed.count == requests + 3)
    await session.stop()
}

@Test func joinedThreadLoadsOncePerConnectionAndRecoversAfterReconnect() async throws {
    let first = ScriptedTransport(capabilities: ["rooms", "history"])
    let second = ScriptedTransport(capabilities: ["rooms", "history"])
    let listing: JSONObject = ["joined": .array([liveRoom("general"), liveRoom("thread", parent: "general")])]
    await first.setListing(listing); await second.setListing(listing)
    let sequence = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sequence.next() })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    try await session.loadRoom("thread")
    let reads = await first.sent.count
    try await session.loadRoom("thread")
    #expect(await first.sent.count == reads)
    await session.reconnect(); try await waitUntil(session, .ready)
    // Bootstrap recovers top-level rooms; the previously loaded thread still
    // needs catch-up because its cached checkpoint belongs to the old socket.
    #expect(await second.sent.filter { $0.method == "history" }.count == 1)
    try await session.loadRoom("thread")
    #expect(await second.sent.filter { $0.method == "history" }.count == 2)
    try await session.loadRoom("thread")
    #expect(await second.sent.filter { $0.method == "history" }.count == 2)
    await session.stop()
}

@Test func leavingAndRejoiningInvalidatesSynchronizedRoom() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms", "history"])
    await socket.setListing(["joined": .array([liveRoom("general")])])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    try await session.loadRoom("general")
    await socket.push(WireFrame(method: "room_update", params: ["left": .array([.object(["room_id": .string("general")])])]))
    try await eventually { await session.snapshot().store.joined.contains("general") == false }
    await socket.push(WireFrame(method: "room_update", params: ["joined": .array([liveRoom("general")])]))
    try await eventually { await session.snapshot().store.joined.contains("general") }
    try await session.loadRoom("general")
    #expect(await socket.sent.filter { $0.method == "history" }.count == 2)
    let reads = await socket.sent.count
    try await session.loadRoom("general")
    #expect(await socket.sent.count == reads)
    await session.stop()
}

@Test func minimalServerReusesCombinedHistoryOnRoomOpen() async throws {
    let socket = ScriptedTransport(capabilities: ["history"])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    try await session.loadRoom("")
    try await session.loadRoom("")
    #expect(await socket.sent.filter { $0.method == "history" }.count == 1)
    await session.stop()
}

@Test func failedInitialThreadRecoveryIsRetriedOnNextOpen() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms", "history"], pages: [
        ["latest_log_id": .string("200"), "history_log_id": .string("100"), "more": .bool(false)],
        [:] // Missing bounds must not mark the thread as synchronized.
    ])
    await socket.setListing(["joined": .array([liveRoom("general"), liveRoom("thread", parent: "general")])])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    await #expect(throws: (any Error).self) { try await session.loadRoom("thread") }
    try await session.loadRoom("thread")
    #expect(await socket.sent.filter { $0.method == "history" }.count == 3)
    try await session.loadRoom("thread")
    #expect(await socket.sent.filter { $0.method == "history" }.count == 3)
    await session.stop()
}

@Test func externalBeginSendsAPreferredOptionOnlyWhenListed() async throws {
    let page: JSONObject = ["external": .object(["url": .string("https://chat.example/oauth/authorize?provider=github")])]
    let socket = ScriptedTransport(capabilities: ["ext:auth_external"], version: 10, auth: ["external", "token"], authResults: [page, page],
        serverFields: ["ext": .object(["auth_external": .object(["options": .array([
            .object(["id": .string("sso"), "label": .string("Acme SSO")]), .object(["id": .string("github"), "label": .string("GitHub")])])])])])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    _ = try await session.beginExternalSignIn(prefer: "github")
    _ = try await session.beginExternalSignIn(prefer: "unknown")
    let begins = await socket.sent.filter { $0.method == "auth" }.compactMap(\.params)
    #expect(begins.first?.object("ext").object("auth_external").string("prefer") == "github")
    #expect(begins.last?["ext"] == nil)
    await session.stop()
}

@Test func passkeyPageBeginsAndRedeemsItsCode() async throws {
    let socket = ScriptedTransport(version: 10, auth: ["webauthn", "token"], authResults: [
        ["challenge_id": .string("ch_1"), "public_key": .object(["rpId": .string("chat.example")]),
         "external": .object(["url": .string("https://chat.example/passkey?action=login")])],
        ["you": .object(["user_id": .string("ada")]), "token": .string("resume")]
    ])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    let page = try await session.beginPasskeyPage(action: .login)
    #expect(page?.url.absoluteString == "https://chat.example/passkey?action=login")
    #expect(await session.snapshot().pendingSignIn == "webauthn")
    let begin = try #require(await socket.sent.first { $0.method == "auth" }?.params)
    #expect(begin.string("scheme") == "webauthn" && begin.string("action") == "login" && begin.string("step") == "begin")
    try await session.authenticate(scheme: "webauthn", fields: ["action": .string("login"), "step": .string("finish"), "code": .string("Hk41")])
    let signedIn = await session.snapshot()
    #expect(signedIn.phase == .ready && signedIn.pendingSignIn == nil)
    await session.stop()
}

@Test func passkeyBeginWithoutAPageLeavesNothingPending() async throws {
    let socket = ScriptedTransport(version: 10, auth: ["webauthn"], authResults: [
        ["challenge_id": .string("ch_1"), "public_key": .object(["rpId": .string("chat.example")])],
        ["external": .object(["url": .string("javascript:alert(1)")])]
    ])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    #expect(try await session.beginPasskeyPage(action: .register) == nil)
    let idle = await session.snapshot()
    #expect(idle.pendingSignIn == nil && idle.phase == .signIn)
    await #expect(throws: ClientError.self) { try await session.beginPasskeyPage(action: .login) }
    #expect(await session.snapshot().pendingSignIn == nil)
    await session.stop()
    let old = ScriptedTransport(version: 9, auth: ["webauthn"])
    let oldSession = ApronSession(transportFactory: { old })
    await oldSession.start(); try await waitUntil(oldSession, .signIn)
    await #expect(throws: ClientError.self) { try await oldSession.beginPasskeyPage(action: .login) }
    #expect(await old.sent.isEmpty)
    await oldSession.stop()
}

@Test func abandonedSignInPageLeavesNothingPendingButKeepsEmailCodes() async throws {
    let page: JSONObject = ["external": .object(["url": .string("https://chat.example/login")])]
    let socket = ScriptedTransport(version: 10, auth: ["external", "email", "token"], authResults: [page, [:]])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    _ = try await session.beginExternalSignIn()
    #expect(await session.snapshot().pendingSignIn == "external")
    await session.abandonSignInPage()
    let idle = await session.snapshot()
    #expect(idle.pendingSignIn == nil && idle.phase == .signIn)
    try await session.requestEmail("ada@example.com")
    await session.abandonSignInPage()
    #expect(await session.snapshot().pendingSignIn == "email")
    await session.stop()
}

@Test func lostSocketDuringExternalSignInKeepsTheCodeUsable() async throws {
    let first = ScriptedTransport(version: 10, auth: ["external", "token"], authResults: [["external": .object(["url": .string("https://chat.example/login")])]])
    let second = ScriptedTransport(version: 10, auth: ["external", "token"])
    let sockets = TransportSequence([first, second])
    let session = ApronSession(transportFactory: { await sockets.next() })
    await session.start(); try await waitUntil(session, .signIn)
    _ = try await session.beginExternalSignIn()
    await first.close()
    try await eventually { await session.snapshot().pendingSignIn == nil }
    // The code works on any connection (§4.12.2), so no "request a new code" error.
    #expect(await session.snapshot().error == nil)
    try await session.authenticate(scheme: "external", fields: ["code": .string("Hk41")])
    #expect(await second.sent.first { $0.method == "auth" }?.params?.string("code") == "Hk41")
    #expect(await session.snapshot().phase == .ready)
    await session.stop()
}

@Test func inboundReadReceiptsAdvanceAndClearOnDisconnect() async throws {
    let socket = ScriptedTransport(capabilities: ["activity"])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    for cursor in ["102", "100", "102"] {
        await socket.push(WireFrame(method: "activity", params: ["room_id": .string("room"), "from": .object(["user_id": .string("bob")]), "read_message_id": .string(cursor)]))
    }
    _ = try await session.perform("test-barrier", params: [:])
    #expect(await session.snapshot().readReceipts["room"]?["bob"] == 102)
    await session.stop()
    #expect(await session.snapshot().readReceipts.isEmpty)
}

@Test func readReceiptsDeliveredDuringRoomListingSurviveBootstrap() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms", "activity"])
    await socket.setListingNotifications([WireFrame(method: "activity", params: ["room_id": .string("general"), "from": .object(["user_id": .string("bob")]), "read_message_id": .string("101")])])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    #expect(await session.snapshot().readReceipts["general"]?["bob"] == 101)
    await socket.push(WireFrame(method: "room_update", params: ["left": .array([.object(["room_id": .string("general")])])]))
    _ = try await session.perform("test-barrier", params: [:])
    #expect(await session.snapshot().readReceipts["general"] == nil)
    await session.stop()
}

@Test func ownReadCursorsFromOtherDevicesBecomeEvents() async throws {
    let socket = ScriptedTransport(capabilities: ["rooms", "activity"])
    // A server that keeps cursors sends them after the listing (§4.6).
    await socket.setListingNotifications([WireFrame(method: "activity", params: ["room_id": .string("general"), "from": .object(["user_id": .string("ada")]), "read_message_id": .string("150")])])
    let session = ApronSession(transportFactory: { socket })
    await session.start(); try await waitUntil(session, .signIn)
    try await session.authenticate(scheme: "guest", fields: [:])
    for (id, from) in [("201", "bob"), ("202", "ada"), ("203", "bob"), ("204", "bob")] {
        await socket.push(WireFrame(method: "message", params: ["message_id": .string(id), "log_id": .string(id), "room_id": .string("general"),
                                                                "from": .object(["user_id": .string(from)]), "body": .object(["text": .string("hi")])]))
    }
    await socket.push(WireFrame(method: "activity", params: ["room_id": .string("general"), "from": .object(["user_id": .string("bob")]), "read_message_id": .string("204")]))
    await socket.push(WireFrame(method: "activity", params: ["room_id": .string("general"), "from": .object(["user_id": .string("ada")]), "read_message_id": .string("201")]))
    _ = try await session.perform("test-barrier", params: [:])
    await session.stop()
    var cursors: [String] = [], counts: [Int] = []
    for await event in session.events {
        if case .readCursor(let room, let message, let unread) = event { #expect(room == "general"); cursors.append(message); counts.append(unread) }
        if case .snapshot(let snapshot) = event, snapshot.phase == .disconnected { break }
    }
    #expect(cursors == ["150", "201"])
    #expect(counts.last == 2) // 203 and 204; 202 is the user's own.
}
