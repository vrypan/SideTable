import AppKit
import Observation
import ApronCore

/// Owns one server's live session and sign-in operations. Application policy is
/// supplied through callbacks; this object does not own profiles or cached views.
@MainActor @Observable
final class ServerConnection {
    private(set) var busy = false
    @ObservationIgnored var session: ApronSession? {
        didSet { if oldValue !== session { browserAttempt = nil } }
    }
    private(set) var browserAttempt: BrowserSignIn.Attempt?
    var awaitingBrowserReturn: Bool { browserAttempt != nil }
    @ObservationIgnored private var listener: Task<Void, Never>?
    @ObservationIgnored private var authenticationOperation = UUID()
    /// The address this connection was made to: the source of `resource`.
    @ObservationIgnored private var address: URL?
    private let makeSession: (URL, String?) -> ApronSession
    private let openURL: (URL) -> Bool

    init(makeSession: @escaping (URL, String?) -> ApronSession = { ApronSession(url: $0, token: $1) },
         openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) }) {
        self.makeSession = makeSession
        self.openURL = openURL
    }

    deinit {
        listener?.cancel()
        let session = session
        Task { await session?.stop() }
    }

    func connect(url: URL, token: String?, seed: HistorySeed?, pageLimit: Int,
                 available: @escaping () -> Bool, diagnostics: (@Sendable (SessionDiagnostic) -> Void)? = nil, receive: @escaping (SessionEvent) -> Void) {
        let old = session
        authenticationOperation = UUID()
        busy = false
        listener?.cancel()
        let session = makeSession(url, token)
        self.session = session
        address = url
        listener = Task { [weak self] in
            await old?.stop()
            guard !Task.isCancelled else { await session.stop(); return }
            await session.setDiagnostics(diagnostics)
            await session.setRecoveryPageLimit(pageLimit)
            if let seed { await session.restore(seed) }
            await session.setConnectionAvailable(available())
            guard !Task.isCancelled else { await session.stop(); return }
            await session.start()
            guard !Task.isCancelled else { await session.stop(); return }
            for await event in session.events {
                guard !Task.isCancelled else { break }
                if case .snapshot(let snapshot) = event, !snapshot.you.isEmpty {
                    self?.browserAttempt = nil
                }
                receive(event)
            }
        }
    }

    func stop() {
        authenticationOperation = UUID()
        busy = false
        browserAttempt = nil
        listener?.cancel()
        let old = session
        Task { await old?.stop() }
    }

    func signIn(scheme: String, fields: JSONObject, reportError: @escaping (String?) -> Void) {
        authenticate(reportError: reportError) { session, _ in
            try await session.authenticate(scheme: scheme, fields: fields)
        }
    }

    func requestEmail(_ email: String, reportError: @escaping (String?) -> Void) {
        authenticate(reportError: reportError) { session, _ in
            try await session.requestEmail(email)
        }
    }

    /// Begins external sign-in and opens the page in the default browser,
    /// never an embedded web view (§4.12.2).
    func requestExternalSignIn(prefer: String? = nil, reportError: @escaping (String?) -> Void) {
        openSignInPage(.external, reportError: reportError) { try await $0.beginExternalSignIn(prefer: prefer) }
    }

    /// Opens the server's passkey page (§4.10.1), where the passkey ceremony
    /// runs on the server's own domain.
    func requestPasskeyPage(_ action: PasskeyAction, reportError: @escaping (String?) -> Void) {
        openSignInPage(.passkey(action), reportError: reportError) { session in
            guard let begin = try await session.beginPasskeyPage(action: action) else { throw PasskeyPageUnavailable() }
            return begin
        }
    }

    struct PasskeyPageUnavailable: LocalizedError {
        var errorDescription: String? {
            "This server offers no passkey page, so its passkeys work only in its own website or apps. Use another sign-in method."
        }
    }

    private func openSignInPage(_ purpose: BrowserSignIn.Purpose, reportError: @escaping (String?) -> Void,
                                begin: @escaping (ApronSession) async throws -> ExternalSignIn.Begin) {
        authenticate(reportError: reportError) { session, operation in
            let page = try await begin(session)
            guard self.authenticationOperation == operation, self.session === session,
                  await session.snapshot().pendingSignIn != nil else { return }
            let attempt = BrowserSignIn.Attempt(purpose: purpose)
            guard let address = self.address, let resource = ExternalSignIn.origin(of: address),
                  let url = ExternalSignIn.authorizationURL(page.url, clientID: BrowserSignIn.clientID,
                                                            redirectURI: BrowserSignIn.redirectURI, pkce: attempt.pkce,
                                                            state: attempt.state, resource: resource) else {
                throw ClientError.invalidSignInProposal
            }
            self.browserAttempt = attempt
            if !self.openURL(url) {
                self.browserAttempt = nil
                reportError("The sign-in page could not be opened. Check your default browser and try again.")
            }
        }
    }

    func cancelBrowserSignIn() {
        guard !busy else { return }
        abandonBrowserSignIn()
    }

    /// Drops the attempt and tells the session that nothing is pending, so it
    /// stops pinging for a code that will never arrive.
    private func abandonBrowserSignIn() {
        browserAttempt = nil
        let session = session
        Task { await session?.abandonSignInPage() }
    }

    func accepts(_ callback: BrowserSignIn.Callback) -> Bool {
        !busy && session != nil && browserAttempt?.matches(callback) == true
    }

    /// Redeems the code on this connection, once (§4.12.2).
    @discardableResult
    func completeBrowserSignIn(_ callback: BrowserSignIn.Callback, reportError: @escaping (String?) -> Void) -> Bool {
        guard accepts(callback), let attempt = browserAttempt else { return false }
        switch callback.outcome {
        case .declined:
            abandonBrowserSignIn()
            reportError("Sign-in was declined on the website.")
        case .failed(let code):
            abandonBrowserSignIn()
            reportError("The sign-in page reported an error (\(code)). Open the sign-in page to try again.")
        case .code(let code):
            // authenticate consumes the attempt synchronously, before any suspension.
            let redemption = attempt.redemption(code: code)
            authenticate(reportError: reportError) { session, _ in
                guard await session.snapshot().you.isEmpty else { return }
                try await session.authenticate(scheme: redemption.scheme, fields: redemption.fields)
            }
        }
        return true
    }

    private func authenticate(reportError: @escaping (String?) -> Void,
                              action: @escaping (ApronSession, UUID) async throws -> Void) {
        guard let session, !busy else { return }
        browserAttempt = nil
        let operation = UUID()
        authenticationOperation = operation
        busy = true
        reportError(nil)
        Task {
            defer { if authenticationOperation == operation { busy = false } }
            do { try await action(session, operation) }
            catch {
                guard authenticationOperation == operation else { return }
                reportError(error.localizedDescription)
            }
        }
    }
}
