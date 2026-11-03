import Foundation
import Observation
import ApronCore

struct LiveTextSnapshot: Sendable {
    var text = ""
    var terminal = TerminalScreen()
    var status = "Connecting…"
    var ended = false
    var replacesContent = true
}

struct LiveTextTaskKey: Hashable {
    let embed: JSONObject
    let account: String
    let active: Bool
    var retry = 0
}

enum LiveTextHTTP {
    /// Only the chat server's own origin is eligible, not trusted-media domains.
    static func allows(_ url: URL, endpoint: URL) -> Bool {
        MediaPolicy.safeLink(url) && url.host?.isEmpty == false && url.fragment == nil &&
            MediaPolicy.allows(url, endpoint: endpoint)
    }

    static func read(_ url: URL, terminal: Bool, configuration: URLSessionConfiguration) -> (values: AsyncStream<LiveTextSnapshot>, session: URLSession) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
        request.setValue("text/plain", forHTTPHeaderField: "Accept")
        let (stream, continuation) = AsyncStream<LiveTextSnapshot>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let receiver = Receiver(terminal: terminal, continuation: continuation)
        let session = URLSession(configuration: configuration, delegate: receiver, delegateQueue: nil)
        let task = session.dataTask(with: request)
        continuation.onTermination = { @Sendable _ in session.invalidateAndCancel() }
        task.resume()
        return (stream, session)
    }

    // URLSession delivers these callbacks serially on its delegate queue. Mutable
    // decoder/screen state is confined to that queue; emitted snapshots are values.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let terminal: Bool
        let continuation: AsyncStream<LiveTextSnapshot>.Continuation
        var decoder = LiveUTF8Decoder()
        var append = AppendText()
        var screen = TerminalScreen()
        var received = 0
        var failure: String?
        init(terminal: Bool, continuation: AsyncStream<LiveTextSnapshot>.Continuation) {
            self.terminal = terminal; self.continuation = continuation
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.mimeType?.lowercased() == "text/plain",
                  http.textEncodingName == nil || ["utf-8", "utf8"].contains(http.textEncodingName!.lowercased()) else {
                failure = "Stream unavailable. Waiting for the final message."
                completionHandler(.cancel); return
            }
            completionHandler(.allow)
        }
        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard failure == nil else { return }
            guard received + data.count <= 64 * 1024 * 1024 else {
                failure = "Live display limit reached. Waiting for the final message."
                dataTask.cancel(); return
            }
            received += data.count
            if !feed(decoder.decode(data)) {
                failure = "Live display limit reached. Waiting for the final message."
                dataTask.cancel()
            }
            publish(status: "Live", ended: false)
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            _ = feed(decoder.decode(Data(), final: true))
            publish(status: failure ?? (error == nil ? "Waiting for final message…" : "Stream interrupted. Waiting for the final message."), ended: true)
            continuation.finish()
        }
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
        func feed(_ text: String) -> Bool {
            if terminal { screen.feed(text); return true }
            return append.feed(text)
        }
        func publish(status: String, ended: Bool) {
            continuation.yield(LiveTextSnapshot(text: append.text, terminal: screen, status: status, ended: ended,
                                                replacesContent: received > 0 || !ended || (failure == nil && status == "Waiting for final message…")))
        }
    }
}

@MainActor @Observable
final class LiveTextReader {
    private(set) var snapshot = LiveTextSnapshot()
    private var identity: [String?]?
    private var operation = UUID()

    func text(for embed: JSONObject, scope: String = "") -> String {
        identity == Self.key(embed, scope: scope) ? snapshot.text : ""
    }
    private static func key(_ embed: JSONObject, scope: String) -> [String?] {
        [scope, embed.string("embed_id"), embed.string("url"), embed.string("kind")]
    }
    func run(embed: JSONObject, endpoint: URL, active: Bool, scope: String = "", sessionConfiguration: URLSessionConfiguration = .ephemeral) async {
        let key = Self.key(embed, scope: scope)
        let operation = UUID(); self.operation = operation
        if identity != key { snapshot = LiveTextSnapshot(); identity = key }
        let terminal = embed.string("kind") == "terminal"
        if terminal, let output = embed.string("output") {
            let result = await Task.detached(priority: .userInitiated) {
                var screen = TerminalScreen()
                // Wire records normally fit 256 KiB. Bound unusually large local records too.
                screen.feed(String(output.prefix(1_048_576)))
                return screen
            }.value
            guard !Task.isCancelled, self.operation == operation else { return }
            snapshot = LiveTextSnapshot(terminal: result, status: "Finished", ended: true)
            return
        }
        guard active else { snapshot.status = "Paused while disconnected"; return }
        guard let address = embed.string("url") else { snapshot.status = "Waiting for writer…"; return }
        guard let url = URL(string: address), LiveTextHTTP.allows(url, endpoint: endpoint) else {
            snapshot.status = "Streaming is only available from this chat server."; snapshot.ended = true; return
        }
        sessionConfiguration.httpCookieStorage = nil
        sessionConfiguration.httpShouldSetCookies = false
        sessionConfiguration.urlCredentialStorage = nil
        sessionConfiguration.urlCache = nil
        sessionConfiguration.timeoutIntervalForResource = 3600
        let connection = LiveTextHTTP.read(url, terminal: terminal, configuration: sessionConfiguration)
        defer { connection.session.invalidateAndCancel() }
        await withTaskCancellationHandler {
            for await value in connection.values {
                guard !Task.isCancelled, self.operation == operation else { return }
                // Every response starts from empty decoder/screen state. Do not append
                // a replayed prefix to the text retained from a previous connection.
                if value.replacesContent { snapshot = value }
                else { snapshot.status = value.status; snapshot.ended = value.ended }
                if !value.ended {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
            }
        } onCancel: { connection.session.invalidateAndCancel() }
    }
}
