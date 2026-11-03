import Foundation
import AppKit
import SwiftUI
import Testing
import ApronCore
@testable import Sidetable

private final class LiveTextStub: URLProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.value(forHTTPHeaderField: "Cookie") == nil)
        #expect(request.value(forHTTPHeaderField: "Accept") == "text/plain")
        let path = request.url!.path
        if request.value(forHTTPHeaderField: "X-Test-Failure") != nil {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)); return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: path == "/redirect" ? 302 : 200,
                                       httpVersion: "HTTP/1.1", headerFields: ["X-Content-Type-Options": "nosniff", "Cache-Control": "no-transform", "Content-Type": path == "/html" ? "text/html" : "text/plain; charset=utf-8"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("Hello ".utf8) + Data([0xf0, 0x9f]))
        if path == "/hold" { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.15) { [self] in
            guard !lock.withLock({ stopped }) else { return }
            client?.urlProtocol(self, didLoad: Data([0x8c, 0x8d]) + Data("\u{8}world".utf8))
            if path == "/fail" { client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost)) }
            else { client?.urlProtocolDidFinishLoading(self) }
        }
    }
    override func stopLoading() { lock.withLock { stopped = true } }
}

private func streamConfiguration() -> URLSessionConfiguration {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [LiveTextStub.self]
    return config
}
private func appendEmbed(_ path: String = "/ok") -> JSONObject {
    ["kind": .string("append"), "embed_id": .string("a"), "url": .string("https://chat.example" + path)]
}

@Test func liveTextOriginDoesNotUseMediaDomainTrust() {
    let endpoint = URL(string: "wss://chat.example/ws")!
    #expect(LiveTextHTTP.allows(URL(string: "https://chat.example:443/live/a")!, endpoint: endpoint))
    for raw in ["https://media.example/live/a", "https://chat.example:444/live/a", "http://chat.example/live/a",
                "https://user:password@chat.example/live/a", "file:///tmp/live", "https://chat.example/live/a#fragment"] {
        #expect(!LiveTextHTTP.allows(URL(string: raw)!, endpoint: endpoint))
    }
}

@MainActor @Test func liveAppendPublishesBeforeEOFAndRetainsTextOnFailure() async throws {
    let reader = LiveTextReader(), endpoint = URL(string: "wss://chat.example/")!
    let embed = appendEmbed("/fail")
    let task = Task { await reader.run(embed: embed, endpoint: endpoint, active: true, sessionConfiguration: streamConfiguration()) }
    for _ in 0..<100 {
        if reader.snapshot.text == "Hello " { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    #expect(reader.snapshot.text == "Hello " && !reader.snapshot.ended)
    await task.value
    #expect(reader.snapshot.text == "Hello world")
    #expect(reader.snapshot.ended && reader.snapshot.status.contains("interrupted"))
    // A second GET replays from the beginning; it must replace, not duplicate.
    await reader.run(embed: embed, endpoint: endpoint, active: true, sessionConfiguration: streamConfiguration())
    #expect(reader.snapshot.text == "Hello world")
}

@MainActor @Test func streamCancellationAndFinalSnapshotAreAuthoritative() async throws {
    let reader = LiveTextReader(), endpoint = URL(string: "wss://chat.example/")!
    let task = Task { await reader.run(embed: appendEmbed("/hold"), endpoint: endpoint, active: true, sessionConfiguration: streamConfiguration()) }
    for _ in 0..<100 {
        if reader.snapshot.text == "Hello " { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    task.cancel(); await task.value
    #expect(reader.snapshot.text == "Hello ")
    let terminal: JSONObject = ["kind": .string("terminal"), "embed_id": .string("t"), "url": .string("https://evil.example/"), "output": .string("\u{1b}[32mDone\rOK\u{1b}[K")]
    await reader.run(embed: terminal, endpoint: endpoint, active: false, sessionConfiguration: streamConfiguration())
    #expect(reader.snapshot.terminal.plainText == "OK")
    #expect(reader.snapshot.status == "Finished")
}

@MainActor @Test func streamsWaitForWriterAndRejectUnsafeOrNonTextResponses() async {
    let reader = LiveTextReader(), endpoint = URL(string: "wss://chat.example/")!
    await reader.run(embed: ["kind": .string("append"), "embed_id": .string("a")], endpoint: endpoint, active: true)
    #expect(reader.snapshot.status == "Waiting for writer…")
    await reader.run(embed: ["kind": .string("append"), "url": .string("https://other.example/live")], endpoint: endpoint, active: true)
    #expect(reader.snapshot.status.contains("only available"))
    for path in ["/html", "/redirect"] {
        await reader.run(embed: appendEmbed(path), endpoint: endpoint, active: true, sessionConfiguration: streamConfiguration())
        #expect(reader.snapshot.text.isEmpty && reader.snapshot.ended)
    }
}

@MainActor @Test func terminalWindowReusesEmbedAndClosesWithoutRetainingServer() async throws {
    var server: ServerModel? = ServerModel(ServerProfile(address: "wss://chat.example/"))
    weak var released = server
    let message: JSONObject = ["message_id": .string("1"), "log_id": .string("1"), "body": .object(["embeds": .array([.object(["embed_id": .string("t"), "kind": .string("terminal"), "output": .string("saved")])])])]
    server!.snapshot.store.apply(WireFrame(method: "message", params: message))
    server!.terminalWindows.open(server: server!, messageID: "1", embedID: "t")
    server!.terminalWindows.open(server: server!, messageID: "1", embedID: "t")
    #expect(server!.terminalWindows.count == 1)
    server!.terminalWindows.closeAll()
    #expect(server!.terminalWindows.count == 0)
    server = nil
    for _ in 0..<100 {
        if released == nil { break }
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(released == nil)
}

@MainActor @Test func failedReconnectRetainsTextButAccountChangeClearsIt() async {
    let reader = LiveTextReader(), endpoint = URL(string: "wss://chat.example/")!
    let embed = appendEmbed()
    await reader.run(embed: embed, endpoint: endpoint, active: true, scope: "ada", sessionConfiguration: streamConfiguration())
    #expect(reader.snapshot.text == "Hello world")
    let unavailable = streamConfiguration()
    unavailable.httpAdditionalHeaders = ["X-Test-Failure": "1"]
    await reader.run(embed: embed, endpoint: endpoint, active: true, scope: "ada", sessionConfiguration: unavailable)
    #expect(reader.snapshot.text == "Hello world")
    #expect(reader.snapshot.ended && reader.snapshot.status.contains("interrupted"))
    await reader.run(embed: embed, endpoint: endpoint, active: false, scope: "ben")
    #expect(reader.snapshot.text.isEmpty)
}

@MainActor @Test func renderTerminalPreview() async throws {
    guard let path = ProcessInfo.processInfo.environment["SIDETABLE_TERMINAL_PREVIEW"] else { return }
    let source = try String(contentsOfFile: path, encoding: .utf8)
    var screen = TerminalScreen(); screen.feed(source)
    #expect(!screen.plainText.contains("\u{1b}"))
    let host = NSHostingView(rootView: TerminalScreenView(screen: screen).frame(width: 850, height: 760))
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 760), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.contentView = nil; window.close() }
    window.contentView = host; window.makeKeyAndOrderFront(nil)
    for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let data = try #require(bitmap.representation(using: .png, properties: [:]))
    let destination = FileManager.default.temporaryDirectory.appendingPathComponent("sidetable-terminal-preview.png")
    try data.write(to: destination)
    print("TERMINAL_PREVIEW " + destination.path)
    if ProcessInfo.processInfo.environment["SIDETABLE_TERMINAL_PREVIEW_EXPORT"] == "1" {
        print("TERMINAL_PREVIEW_DATA " + data.base64EncodedString())
    }
}
