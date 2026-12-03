import Foundation
import Testing
import ApronCore
@testable import Sidetable

private actor ConnectionTransport: ChatTransport {
    private var frames = [WireFrame(method: "server", params: ["apron": .number(10), "auth": .array([.string("guest"), .string("email"), .string("external"), .string("webauthn")])])]
    private var receiver: CheckedContinuation<WireFrame, any Error>?
    private(set) var authRequests = 0
    private(set) var authParams: [JSONObject] = []
    private(set) var closed = false
    private var held: WireFrame?
    private let passkeyPage: Bool
    init(passkeyPage: Bool = true) { self.passkeyPage = passkeyPage }

    func send(_ frame: WireFrame) async throws {
        guard let id = frame.id else { return }
        if frame.method == "auth" {
            authRequests += 1
            authParams.append(frame.params ?? [:])
            if frame.params?["token"] != nil || frame.params?["code"] != nil {
                held = WireFrame(id: id, result: ["you": .object(["user_id": .string("ada")]), "token": .string("saved-token")])
                return
            }
            if frame.params?.string("scheme") == "webauthn" {
                held = WireFrame(id: id, result: passkeyPage
                    ? ["challenge_id": .string("c"), "external": .object(["url": .string("https://example.com/passkey?action=login")])]
                    : ["challenge_id": .string("c"), "public_key": .object([:])])
                return
            }
            held = WireFrame(id: id, result: ["external": .object(["url": .string("https://example.com/sign-in?provider=x")])])
        } else { push(WireFrame(id: id, result: [:])) }
    }
    func release() {
        if let held { push(held); self.held = nil }
    }
    private func push(_ frame: WireFrame) {
        if let receiver { self.receiver = nil; receiver.resume(returning: frame) }
        else { frames.append(frame) }
    }
    func receive() async throws -> WireFrame {
        if closed { throw ClientError.disconnected }
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    func close() {
        closed = true
        receiver?.resume(throwing: ClientError.disconnected)
        receiver = nil
    }
}

@MainActor private func waitForConnection(_ condition: () async -> Bool) async throws {
    for _ in 0..<200 {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(await condition())
}

@MainActor @Test func replacingConnectionSuppressesOldAuthenticationCompletion() async throws {
    let firstTransport = ConnectionTransport(), secondTransport = ConnectionTransport()
    let first = ApronSession(transportFactory: { firstTransport })
    let second = ApronSession(transportFactory: { secondTransport })
    var sessions = [first, second]
    var tokens: [String?] = []
    let connection = ServerConnection(makeSession: { _, token in
        tokens.append(token)
        return sessions.removeFirst()
    })
    defer { connection.stop() }
    let url = try #require(URL(string: "wss://example.com/"))
    var error: String? = "previous error"
    connection.connect(url: url, token: "saved-token", seed: nil, pageLimit: 5, available: { true }, receive: { _ in })
    try await waitForConnection { await first.snapshot().phase == .signIn }
    connection.requestEmail("ada@example.com", reportError: { error = $0 })
    #expect(connection.busy && error == nil)
    // Repeated actions are ignored while the first request is outstanding.
    connection.requestEmail("ben@example.com", reportError: { error = $0 })
    try await waitForConnection { await firstTransport.authRequests == 1 }
    connection.connect(url: url, token: nil, seed: nil, pageLimit: 5, available: { true }, receive: { _ in })
    #expect(!connection.busy && connection.session === second)
    try await waitForConnection { await second.snapshot().phase == .signIn }
    connection.requestEmail("ben@example.com", reportError: { error = $0 })
    try await waitForConnection { await secondTransport.authRequests == 1 }
    #expect(connection.busy && error == nil)
    #expect(await firstTransport.closed)
    #expect(tokens.count == 2 && tokens[0] == "saved-token" && tokens[1] == nil)
    await secondTransport.release()
    try await waitForConnection { !connection.busy }
    #expect(error == nil)
}

@MainActor @Test func externalSignInReportsBrowserFailureAndReleasesBusyState() async throws {
    let transport = ConnectionTransport()
    let session = ApronSession(transportFactory: { transport })
    var opened: [URL] = []
    let connection = ServerConnection(makeSession: { _, _ in session }, openURL: { opened.append($0); return false })
    defer { connection.stop() }
    connection.connect(url: try #require(URL(string: "wss://example.com/")), token: nil, seed: nil,
                       pageLimit: 5, available: { true }, receive: { _ in })
    try await waitForConnection { await session.snapshot().phase == .signIn }
    var error: String?
    connection.requestExternalSignIn(reportError: { error = $0 })
    try await waitForConnection { await transport.authRequests == 1 }
    await transport.release()
    try await waitForConnection { !connection.busy }
    let page = try #require(opened.first.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
    #expect(opened.count == 1 && page.host == "example.com" && page.path == "/sign-in")
    let query = Dictionary(uniqueKeysWithValues: (page.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(query["provider"] == "x" && query["response_type"] == "code" && query["code_challenge_method"] == "S256")
    #expect(query["client_id"] == "chat.sidetable.mac" && query["redirect_uri"] == "chat.sidetable.mac:/signed-in")
    #expect(query["resource"] == "https://example.com" && query["state"]?.isEmpty == false)
    #expect(query["code_challenge"]?.count == 43)
    #expect(!connection.awaitingBrowserReturn)
    #expect(error == "The sign-in page could not be opened. Check your default browser and try again.")
}

@MainActor @Test func releasingConnectionStopsItsSessionAndListener() async throws {
    let transport = ConnectionTransport()
    let session = ApronSession(transportFactory: { transport })
    var connection: ServerConnection? = ServerConnection(makeSession: { _, _ in session })
    weak var released = connection
    var receivedSignIn = false
    connection?.connect(url: try #require(URL(string: "wss://example.com/")), token: nil, seed: nil,
                        pageLimit: 5, available: { true }, receive: { event in
        if case .snapshot(let value) = event, value.phase == .signIn { receivedSignIn = true }
    })
    try await waitForConnection { receivedSignIn }
    connection = nil
    #expect(released == nil)
    try await waitForConnection { await transport.closed }
}

@MainActor @Test func protocolWarningsAreOncePerServerAndVersion() {
    let server = ServerModel(ServerProfile(address: "wss://chat.example/"))
    #expect(server.protocolWarning == nil)
    server.snapshot.server = ["apron": .number(10)]
    #expect(server.protocolWarning == nil)
    server.snapshot.server = ["apron": .number(11)]
    #expect(server.protocolWarning == nil)
    server.snapshot.server = ["apron": .number(12)]
    #expect(server.protocolWarning?.contains("version 12") == true)
    #expect(server.protocolWarning?.contains("wss://chat.example/") == true)
    server.acknowledgeProtocolWarning()
    #expect(server.protocolWarning == nil)
    server.snapshot = SessionSnapshot()
    server.snapshot.server = ["apron": .number(12)]
    #expect(server.protocolWarning == nil)
    server.snapshot.server = ["apron": .number(13)]
    #expect(server.protocolWarning != nil)
    let other = ServerModel(ServerProfile(address: "wss://other.example/"))
    other.snapshot.server = ["apron": .number(12)]
    #expect(other.protocolWarning != nil)
}

@Test func browserCallbacksValidateAndExpire() throws {
    let now = Date()
    let attempt = BrowserSignIn.Attempt(now: now)
    let url = URL(string: "chat.sidetable.mac:/signed-in?code=a%2Bb%3Dc&state=\(attempt.state)&iss=https%3A%2F%2Fevil.example")!
    let callback = try #require(BrowserSignIn.parse(url))
    #expect(callback.outcome == .code("a+b=c"))
    #expect(attempt.matches(callback, now: now))
    #expect(!attempt.matches(callback, now: now.addingTimeInterval(BrowserSignIn.lifetime)))
    #expect(!BrowserSignIn.Attempt(now: now).matches(callback, now: now))
    #expect(BrowserSignIn.parse(URL(string: "chat.sidetable.mac:/signed-in?error=access_denied&state=s")!)?.outcome == .declined)
    #expect(BrowserSignIn.parse(URL(string: "chat.sidetable.mac:/signed-in?error=server_error%20%3Cb%3E&state=s")!)?.outcome == .failed("server_error"))
    for raw in ["chat.sidetable.mac:/signed-in?code=secret", "chat.sidetable.mac:/signed-in?state=s&code=",
                "chat.sidetable.mac:/signed-in?state=s&state=s&code=t", "chat.sidetable.mac:/signed-in?state=s&code=a&code=b",
                "chat.sidetable.mac:/signed-in?state=s#code=t", "chat.sidetable.mac:/other?state=s&code=t",
                "chat.sidetable.mac://host/signed-in?state=s&code=t", "chat.sidetable.mac:/signed-in?state=s&code=a%0Ab",
                "sidetable://signin#state=s&token=t"] {
        #expect(BrowserSignIn.parse(URL(string: raw)!) == nil)
    }
}

@MainActor @Test func browserCallbackIsSingleUseAndBoundToCurrentProposal() async throws {
    let transport = ConnectionTransport()
    let session = ApronSession(transportFactory: { transport })
    let connection = ServerConnection(makeSession: { _, _ in session }, openURL: { _ in true })
    defer { connection.stop() }
    connection.connect(url: URL(string: "wss://example.com/")!, token: nil, seed: nil,
                       pageLimit: 5, available: { true }, receive: { _ in })
    try await waitForConnection { await session.snapshot().phase == .signIn }
    connection.requestExternalSignIn(reportError: { _ in })
    try await waitForConnection { await transport.authRequests == 1 }
    await transport.release()
    try await waitForConnection { !connection.busy }
    let old = try #require(connection.browserAttempt)
    #expect(!connection.accepts(.init(state: "wrong", outcome: .code("secret"))))
    connection.requestExternalSignIn(reportError: { _ in })
    #expect(!connection.accepts(.init(state: old.state, outcome: .code("secret"))))
    try await waitForConnection { await transport.authRequests == 2 }
    await transport.release()
    try await waitForConnection { !connection.busy }
    let attempt = try #require(connection.browserAttempt)
    let callback = BrowserSignIn.Callback(state: attempt.state, outcome: .code("secret"))
    #expect(connection.completeBrowserSignIn(callback, reportError: { _ in }))
    #expect(!connection.completeBrowserSignIn(callback, reportError: { _ in }))
    #expect(connection.browserAttempt == nil)
    try await waitForConnection { await transport.authRequests == 3 }
    await transport.release()
    try await waitForConnection { !connection.busy }
}

@MainActor @Test func declinedBrowserSignInEndsTheAttemptWithoutRedeeming() async throws {
    let transport = ConnectionTransport()
    let session = ApronSession(transportFactory: { transport })
    let connection = ServerConnection(makeSession: { _, _ in session }, openURL: { _ in true })
    defer { connection.stop() }
    connection.connect(url: URL(string: "wss://example.com/")!, token: nil, seed: nil,
                       pageLimit: 5, available: { true }, receive: { _ in })
    try await waitForConnection { await session.snapshot().phase == .signIn }
    connection.requestExternalSignIn(reportError: { _ in })
    try await waitForConnection { await transport.authRequests == 1 }
    await transport.release()
    try await waitForConnection { !connection.busy }
    let attempt = try #require(connection.browserAttempt)
    var error: String?
    #expect(connection.completeBrowserSignIn(.init(state: attempt.state, outcome: .declined), reportError: { error = $0 }))
    #expect(error == "Sign-in was declined on the website." && !connection.awaitingBrowserReturn)
    #expect(await transport.authRequests == 1)
    // Nothing is pending any more, so the idle sign-in screen stops pinging.
    try await waitForConnection { await session.snapshot().pendingSignIn == nil }
    // Cancelling while waiting for the browser does the same.
    connection.requestExternalSignIn(reportError: { _ in })
    try await waitForConnection { await transport.authRequests == 2 }
    await transport.release()
    try await waitForConnection { !connection.busy }
    #expect(await session.snapshot().pendingSignIn == "external" && connection.awaitingBrowserReturn)
    connection.cancelBrowserSignIn()
    try await waitForConnection { await session.snapshot().pendingSignIn == nil }
    #expect(!connection.awaitingBrowserReturn)
}

@MainActor @Test func browserReturnRoutesToOriginalServerAndNeverReviewsUnknownTokens() async throws {
    let model = AppModel(preview: true)
    let transport = ConnectionTransport()
    let session = ApronSession(transportFactory: { transport })
    let connection = ServerConnection(makeSession: { _, _ in session }, openURL: { _ in true })
    let server = ServerModel(ServerProfile(address: "wss://original.example/"), connection: connection)
    model.servers.append(server)
    defer { connection.stop() }
    connection.connect(url: URL(string: server.profile.address)!, token: nil, seed: nil,
                       pageLimit: 5, available: { true }, receive: { _ in })
    try await waitForConnection { await session.snapshot().phase == .signIn }
    connection.requestExternalSignIn(reportError: { _ in })
    try await waitForConnection { await transport.authRequests == 1 }
    await transport.release()
    try await waitForConnection { !connection.busy }
    let attempt = try #require(connection.browserAttempt)
    let callback = URL(string: "chat.sidetable.mac:/signed-in?state=\(attempt.state)&code=private-code&iss=https://attacker.example")!
    model.receiveLink(callback)
    #expect(model.selectedServer == server.id)
    #expect(!model.showOpenLink && model.openLinkText.isEmpty)
    try await waitForConnection { await transport.authRequests == 2 }
    let approval = try #require(await transport.authParams.last)
    #expect(approval.string("scheme") == "external" && approval.string("code") == "private-code")
    #expect(approval.string("code_verifier") == attempt.pkce.verifier && approval["token"] == nil)
    #expect(approval.string("redirect_uri") == "chat.sidetable.mac:/signed-in" && approval.string("client_id") == "chat.sidetable.mac")
    #expect(!model.servers.contains { $0.profile.address.contains("attacker") })
    await transport.release()
    try await waitForConnection { !connection.busy }
    #expect(await session.snapshot().you.string("user_id") == "ada")
    model.receiveLink(callback)
    #expect(model.globalError != nil && model.globalError?.contains("private-code") == false)
    #expect(!model.showOpenLink && model.openLinkText.isEmpty)
    #expect(await transport.authRequests == 2)
}

@MainActor @Test func passkeyPageOpensWithPKCEAndFinishesTheCeremony() async throws {
    let transport = ConnectionTransport()
    let session = ApronSession(transportFactory: { transport })
    var opened: [URL] = []
    let connection = ServerConnection(makeSession: { _, _ in session }, openURL: { opened.append($0); return true })
    defer { connection.stop() }
    connection.connect(url: URL(string: "wss://example.com/ws")!, token: nil, seed: nil,
                       pageLimit: 5, available: { true }, receive: { _ in })
    try await waitForConnection { await session.snapshot().phase == .signIn }
    connection.requestPasskeyPage(.register, reportError: { _ in })
    try await waitForConnection { await transport.authRequests == 1 }
    await transport.release()
    try await waitForConnection { !connection.busy }
    let begin = try #require(await transport.authParams.first)
    #expect(begin.string("scheme") == "webauthn" && begin.string("action") == "register" && begin.string("step") == "begin")
    let page = try #require(opened.first.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
    let query = Dictionary(uniqueKeysWithValues: (page.queryItems ?? []).map { ($0.name, $0.value ?? "") })
    #expect(page.path == "/passkey" && query["action"] == "login" && query["resource"] == "https://example.com")
    #expect(query["code_challenge_method"] == "S256" && query["redirect_uri"] == "chat.sidetable.mac:/signed-in")
    let attempt = try #require(connection.browserAttempt)
    #expect(attempt.purpose == .passkey(.register))
    #expect(connection.completeBrowserSignIn(.init(state: attempt.state, outcome: .code("page-code")), reportError: { _ in }))
    try await waitForConnection { await transport.authRequests == 2 }
    let finish = try #require(await transport.authParams.last)
    #expect(finish.string("scheme") == "webauthn" && finish.string("action") == "register" && finish.string("step") == "finish")
    #expect(finish.string("code") == "page-code" && finish.string("code_verifier") == attempt.pkce.verifier)
    #expect(finish.string("client_id") == "chat.sidetable.mac" && finish["challenge_id"] == nil && finish["credential"] == nil)
    await transport.release()
    try await waitForConnection { !connection.busy }
    #expect(await session.snapshot().you.string("user_id") == "ada")
}

@MainActor @Test func passkeyBeginWithoutAPageExplainsWhy() async throws {
    let transport = ConnectionTransport(passkeyPage: false)
    let session = ApronSession(transportFactory: { transport })
    var opened = false
    let connection = ServerConnection(makeSession: { _, _ in session }, openURL: { _ in opened = true; return true })
    defer { connection.stop() }
    connection.connect(url: URL(string: "wss://example.com/")!, token: nil, seed: nil,
                       pageLimit: 5, available: { true }, receive: { _ in })
    try await waitForConnection { await session.snapshot().phase == .signIn }
    var error: String?
    connection.requestPasskeyPage(.login, reportError: { error = $0 })
    try await waitForConnection { await transport.authRequests == 1 }
    await transport.release()
    try await waitForConnection { !connection.busy }
    #expect(!opened && !connection.awaitingBrowserReturn)
    #expect(error == ServerConnection.PasskeyPageUnavailable().errorDescription)
}
