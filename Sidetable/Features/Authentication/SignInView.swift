import SwiftUI
import AppKit
import ApronCore

struct SignInView: View {
    @Bindable var model: AppModel
    @Bindable var server: ServerModel
    @State private var name = ""
    @State private var token = ""
    @State private var email = ""
    @State private var code = ""
    @State private var tokenExpanded: Bool?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                AvatarView(name: server.displayTitle, size: 56, source: server.serverAvatar, endpoint: URL(string: server.profile.address), cache: server.avatars)
                Text(userText: server.displayTitle).font(.title.weight(.semibold))
                Text(userText: server.profile.address).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                if let description = server.serverDescription { MarkdownMessageView(source: description, size: 13, endpoint: server.profile.address, emojiStore: server.emojis) }
                if let welcome = server.snapshot.server.string("welcome") { MarkdownMessageView(source: welcome, size: 13, endpoint: server.profile.address, emojiStore: server.emojis) }
                let schemes = Set(server.snapshot.server.strings("auth") + server.snapshot.server.strings("signup"))
                let saved = model.savedAccounts(server)
                if !saved.isEmpty {
                    GroupBox(saved.count == 1 ? "Saved account" : "Saved accounts") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Accounts you signed out of on this Mac stay saved until you forget them.")
                                .font(.caption).foregroundStyle(.secondary)
                            ForEach(saved, id: \.self) { account in
                                HStack {
                                    Button("Continue as @\(account)") { model.continueAs(account, server: server) }
                                        .buttonStyle(.borderedProminent).accessibilityIdentifier("continueAs-" + account)
                                    Button("Forget") { model.forgetSavedAccount(account, server: server) }
                                        .help("Remove @\(account)’s saved sign-in from Keychain")
                                }
                            }
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if schemes.contains("guest") {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            TextField("Display name", text: $name).textFieldStyle(.roundedBorder)
                            Text("Guest identities may change after reconnecting.").font(.caption).foregroundStyle(.secondary)
                            Button("Continue as Guest") { model.signIn(server, scheme: "guest", fields: ["name": .string(name)]) }
                                .buttonStyle(.borderedProminent).accessibilityIdentifier("guestSignIn")
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    } label: { Text(userText: title("guest", default: "Join as a guest")) }
                }
                if schemes.contains("email") {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            TextField("Email address", text: $email).textFieldStyle(.roundedBorder)
                            Button(server.snapshot.pendingSignIn == "email" ? "Send a New Code" : "Send Code") { code = ""; model.requestEmail(email, server: server) }.disabled(email.isEmpty)
                            if server.snapshot.pendingSignIn == "email" {
                                TextField("Code from your email", text: $code).textFieldStyle(.roundedBorder)
                                Button("Verify Code") { model.signIn(server, scheme: "email", fields: ["token": .string(code)]) }.disabled(code.isEmpty)
                            }
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    } label: { Text(userText: title("email", default: "Sign in with email")) }
                }
                if passkeys {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Use a passkey on the server’s passkey page in your browser, then allow it to return to SideTable.")
                                .font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Sign In with a Passkey") { model.requestPasskeyPage(server: server, action: .login) }
                                if signupSchemes.contains("webauthn") {
                                    Button("Create an Account") { model.requestPasskeyPage(server: server, action: .register) }
                                }
                            }.disabled(server.connection.busy)
                            if case .passkey = server.connection.browserAttempt?.purpose { waitingForBrowser }
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    } label: { Text(userText: title("webauthn", default: "Sign in with a passkey")) }
                }
                if schemes.contains("external"), ExternalSignIn.supports(server.snapshot.server["apron"]) {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Sign in or create an account on the server’s website, then allow it to return to SideTable.")
                                .font(.caption).foregroundStyle(.secondary)
                            let options = ExternalSignIn.options(server.snapshot.server)
                            if options.isEmpty {
                                Button("Open Sign-in Page") { model.requestExternalSignIn(server: server) }
                                    .disabled(server.connection.busy)
                            } else {
                                // ext:auth_external: one choice per option, in the server's order.
                                FlowButtons(options: options) { model.requestExternalSignIn(server: server, prefer: $0.id) }
                                    .disabled(server.connection.busy)
                            }
                            if server.connection.browserAttempt?.purpose == .external { waitingForBrowser }
                        }.padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    } label: { Text(userText: title("external", default: "Sign in with your browser")) }
                }
                if schemes.contains("token") {
                    // Expand when a token is the only way to get a full account.
                    let tokenOnly = !schemes.contains("email") && !passkeys && !(schemes.contains("external") && ExternalSignIn.supports(server.snapshot.server["apron"]))
                    DisclosureGroup(isExpanded: Binding(get: { tokenExpanded ?? tokenOnly }, set: { tokenExpanded = $0 })) {
                        VStack(alignment: .leading, spacing: 10) {
                            if SignInToken.isPublicServer(server.profile.address) {
                                Text("To get a token for Apron’s public server:").font(.caption).foregroundStyle(.secondary)
                                Text("1. Open web.apron.chat and sign in, or create an account with a passkey.\n2. In any room, send `/invite-device mac` (any name works).\n3. Paste the token or the sign-in link from the reply here.")
                                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                                Link("Open web.apron.chat", destination: URL(string: "https://web.apron.chat/")!)
                            } else {
                                Text("Your server provides tokens. On many Apron servers, sign in on the server’s website and send `/invite-device <name>`; the reply contains a token and a sign-in link.")
                                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                            SecureField("Token or sign-in link", text: $token).textFieldStyle(.roundedBorder).onSubmit(signInWithToken)
                            Button("Sign In", action: signInWithToken).disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }.padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
                    } label: { Text(userText: title("token", default: "Sign in with a token")) }
                }
                if schemes.isDisjoint(with: ["guest", "email", "token"]) && !passkeys && !(schemes.contains("external") && ExternalSignIn.supports(server.snapshot.server["apron"])) {
                    Text("This server does not offer a sign-in method supported by this build.").foregroundStyle(.orange)
                }
                if server.busy { ProgressView().controlSize(.small) }
            }.disabled(server.busy).padding(36).frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
        }
    }
    /// A scheme's heading: the server's label (§3.2) after "Sign in with", or ours.
    private func title(_ scheme: String, default fallback: String) -> String {
        SignInLabels.label(scheme, server: server.snapshot.server).map { "Sign in with " + $0 } ?? fallback
    }
    /// Passkeys run on the server's passkey page (§4.10.1), which arrived in v10.
    private var passkeys: Bool {
        server.snapshot.server.strings("auth").contains("webauthn") || signupSchemes.contains("webauthn")
            ? ExternalSignIn.supports(server.snapshot.server["apron"]) : false
    }
    /// `server.signup` lists the schemes that create accounts; absent, the same as `auth` (§3.2).
    private var signupSchemes: [String] {
        server.snapshot.server["signup"] == nil ? server.snapshot.server.strings("auth") : server.snapshot.server.strings("signup")
    }
    private var waitingForBrowser: some View {
        HStack {
            Text("Waiting for your browser. Confirm there to return to SideTable.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Cancel") { server.connection.cancelBrowserSignIn() }.buttonStyle(.link).font(.caption)
        }
    }
    private func signInWithToken() {
        do {
            let value = try SignInToken.parse(token, endpoint: server.profile.address)
            guard !value.isEmpty else { return }
            model.signIn(server, scheme: "token", fields: ["token": .string(value)])
        } catch { server.error = error.localizedDescription }
        token = ""
    }
}

/// The `ext:auth_external` choices, in a row when they fit, else stacked.
private struct FlowButtons: View {
    let options: [ExternalSignIn.Option]
    let choose: (ExternalSignIn.Option) -> Void
    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { buttons }
            VStack(alignment: .leading) { buttons }
        }
    }
    @ViewBuilder private var buttons: some View {
        ForEach(options) { option in
            Button { choose(option) } label: { Text(userText: option.label) }
                .help("Sign in with \(option.label)")
        }
    }
}
