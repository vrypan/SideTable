import SwiftUI
import AppKit
import ApronCore

struct ContentView: View {
    @Bindable var model: AppModel
    @State private var visibility: NavigationSplitViewVisibility =
        ProcessInfo.processInfo.arguments.contains("--preview-sidebar-hidden") ? .detailOnly : .all
    private var warningServer: ServerModel? { model.servers.first { $0.protocolWarning != nil } }
    private var alertMessage: String? { model.globalError ?? warningServer?.protocolWarning }
    private func dismissAlert() {
        if model.globalError != nil { model.globalError = nil }
        else { warningServer?.acknowledgeProtocolWarning() }
    }
    var body: some View {
        NavigationSplitView(columnVisibility: $visibility) {
            SidebarView(model: model)
                // One surface from the traffic lights down to the account: the
                // sidebar's part of the bar takes the sidebar's color.
                .background(Color(nsColor: Surface.sidebar).ignoresSafeArea())
                // A full-height line on its right edge, as Safari's sidebar has.
                .overlay(alignment: .trailing) {
                    Rectangle().fill(Color(nsColor: Surface.edge)).frame(width: 1).ignoresSafeArea()
                }
                // The system's toggle sits in a glass circle; ours is flat, at the
                // trailing edge of the sidebar's part of the bar. It stays in the
                // bar while the sidebar is hidden.
                .toolbar(removing: .sidebarToggle)
                .toolbar {
                    if #available(macOS 26.0, *) {
                        ToolbarSpacer(.flexible)
                        ToolbarItem(placement: .automatic) { sidebarToggle }.sharedBackgroundVisibility(.hidden)
                    } else {
                        ToolbarItem(placement: .primaryAction) { sidebarToggle }
                    }
                }
                .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 320)
        } detail: {
            // The members sidebar sits between room navigation and the conversation.
            HStack(spacing: 0) {
                Group {
                    if model.showMembers {
                        membersColumn
                            .overlay(alignment: .topTrailing) {
                                membersToggle.padding(8)
                            }
                            .frame(width: model.membersWidth)
                        ResizeHandle(width: model.membersWidth, range: AppModel.membersWidthRange,
                                     defaultWidth: AppModel.defaultMembersWidth, leadingEdge: false,
                                     title: "members panel", identifier: "membersResizeHandle") { width in
                            model.membersWidth = width
                        } finished: {
                            model.saveMembersPanel()
                        }
                    } else {
                        VStack(spacing: 0) {
                            membersToggle.padding(.top, 8)
                            if let panel = model.activePanel,
                               let server = model.servers.first(where: { $0.id == panel.serverID && $0.account == panel.account }) {
                                CollapsedMembersView(model: model, server: server, room: panel.room)
                                    .id(panel.key)
                            } else {
                                Spacer(minLength: 0)
                            }
                        }
                        .frame(width: 44)
                        Rectangle().fill(.separator).frame(width: 1)
                    }
                }
                .frame(maxHeight: .infinity)
                .background(Color(nsColor: Surface.content), ignoresSafeAreaEdges: [])
                discussions
                    .frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                    // Scroll views draw into the titlebar's area; keep the transcript below it.
                    .clipped()
                    .layoutPriority(1)
            }
            // The window keeps its title for the Window menu and Mission Control;
            // the bar shows the server and room as a path instead.
            .navigationTitle(model.conversationWindowTitle)
            // The conversation's surface stops at the titlebar. The conversation's
            // part of the bar has its own shade, with a line between them.
            .background(Color(nsColor: Surface.content), ignoresSafeAreaEdges: [])
            .overlay(alignment: .top) { Rectangle().fill(Color(nsColor: Surface.edge)).frame(height: 1) }
            .background(Color(nsColor: Surface.titlebar).ignoresSafeArea())
            .toolbar {
                // Plain title text, rather than in the toolbar's capsule.
                if #available(macOS 26.0, *) {
                    ToolbarItem(placement: .primaryAction) { ServerTitleBar(model: model) }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .primaryAction) { ServerTitleBar(model: model) }
                }
            }
        }
        .toolbar(removing: .title)
        // The sidebar and the conversation paint their own parts of the bar, so
        // the sidebar's edge line can run through it. The system's bar
        // background is one color for the whole window and would cover both.
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // Required, not only a style: with the default soft edge, the sidebar's
        // scroll view renders blank under the colored bar in window snapshots.
        .modifier(HardScrollEdges())
        .onAppear { model.ensureInitialPanel() }
        .sheet(isPresented: $model.showServerSignIn) {
            if let server = model.current { SignInView(model: model, server: server).frame(minWidth: 420, minHeight: 360) }
        }
        .onChange(of: model.current?.snapshot.phase) { if model.current?.snapshot.phase == .ready { model.showServerSignIn = false } }
        .sheet(isPresented: $model.showAddServer) { AddServerView(model: model) }
        .sheet(isPresented: $model.showOpenLink) { OpenLinkView(model: model) }
        .sheet(isPresented: Binding(get: { model.linkedUser != nil }, set: { if !$0 { model.linkedUser = nil } })) {
            if let server = model.current, let user = model.linkedUser {
                UserProfileView(model: model, server: server, recorded: ["user_id": .string(user)])
            }
        }
        .sheet(isPresented: $model.showJump) { JumpView(model: model) }
        .alert("SideTable", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { dismissAlert() } })) {
            Button("OK", role: .cancel) { }
        } message: { Text(userText: alertMessage ?? "") }
    }

    private var sidebarToggle: some View {
        let hidden = visibility == .detailOnly
        return Button { withAnimation { visibility = hidden ? .all : .detailOnly } } label: {
            Image(systemName: "sidebar.left").font(.system(size: 15)).frame(width: 28, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(hidden ? "Show Sidebar" : "Hide Sidebar")
        .accessibilityLabel(hidden ? "Show Sidebar" : "Hide Sidebar")
        .accessibilityIdentifier("sidebarToggle")
    }

    private var discussions: some View {
        VStack(spacing: 0) {
            if model.preview {
                Text("Preview · Sample conversations · No server connection")
                    .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(6).background(.quaternary.opacity(0.3))
            }
            if let server = model.current {
                if model.activePanel?.serverID != server.id { ServerNoticesView(model: model, server: server) }
                if let until = server.snapshot.roomListingRetryAt {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        if until > context.date {
                            Label("Room and member refresh paused by the server. Try again in \(ceil(until.timeIntervalSince(context.date)).formatted(.number.precision(.fractionLength(0)))) seconds. Message history remains available.", systemImage: "clock")
                                .font(.callout).foregroundStyle(.secondary)
                                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                if let error = server.error ?? server.snapshot.error {
                    HStack {
                        Image(systemName: "exclamationmark.circle").foregroundStyle(.orange)
                        Text(userText: error).font(.callout).textSelection(.enabled)
                        Spacer()
                        Button { server.error = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).help("Dismiss error")
                    }.padding(12).background(.orange.opacity(0.08))
                }
                if !model.panels.isEmpty {
                    ConversationContainerView(model: model)
                } else if [.signIn, .authenticating].contains(server.snapshot.phase) {
                    SignInView(model: model, server: server)
                } else {
                    ContentUnavailableView {
                        Label("Choose a conversation", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("Click a room to open it.")
                    } actions: {
                        if server.snapshot.phase != .ready {
                            Button("Reconnect") { Task { await server.session?.reconnect() } }
                        }
                    }
                }
            } else {
                WelcomeView { model.showAddServer = true }
            }
        }
    }

    private var membersToggle: some View {
        Button { model.showMembers.toggle() } label: {
            Image(systemName: model.showMembers ? "person.2.fill" : "person.2")
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(model.showMembers ? "Collapse members panel" : "Expand members panel")
        .accessibilityLabel(model.showMembers ? "Collapse members panel" : "Expand members panel")
        .accessibilityIdentifier("toggleMembers")
    }

    private var membersColumn: some View {
        Group {
            if let panel = model.activePanel,
               let server = model.servers.first(where: { $0.id == panel.serverID && $0.account == panel.account }) {
                MembersView(model: model, server: server, room: panel.room)
                    .id(panel.key)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("discussionMembers")
            } else {
                Text("Select a discussion to see its members.")
                    .foregroundStyle(.secondary).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// The conversation's titlebar: the current server, as a menu with its
/// connection status, then the room, as a path. It stays when the sidebar
/// is collapsed.
struct ServerTitleBar: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @State private var detailsServer: ServerModel?
    @State private var removingServer: ServerModel?
    @State private var hovered = false
    @State private var anchor = MenuAnchor()

    var body: some View {
        HStack(spacing: 8) {
            if let server = model.current {
                Button { showMenu(server) } label: {
                    HStack(spacing: 7) {
                        AvatarView(name: server.displayTitle, size: 18, source: server.serverAvatar,
                                   endpoint: URL(string: server.profile.address), cache: server.avatars)
                            .overlay(alignment: .bottomTrailing) { ConnectionDot(phase: server.snapshot.phase).offset(x: 3, y: 3) }
                        Text(userText: server.displayTitle).font(Self.titleFont).lineLimit(1)
                        // The sidebar lists one server; this is the only sign of the others.
                        if model.unreadElsewhere > 0 {
                            SidebarCountBadge(count: model.unreadElsewhere, color: .accentColor)
                                .accessibilityIdentifier("unreadElsewhere")
                        }
                    }
                    // The hover fill reaches past the text; negative margins keep the
                    // text where an unpadded title would be.
                    .padding(.horizontal, 5).padding(.vertical, 3)
                    .background(hovered ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .background(MenuAnchorView(anchor: anchor))
                    .contentShape(Rectangle())
                    .padding(.horizontal, -5).padding(.vertical, -3)
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 }
                .help("\(server.displayTitle)\n\(server.profile.address)\n\(server.snapshot.phase.rawValue)"
                      + (model.unreadElsewhere > 0 ? "\n\(model.unreadElsewhere) unread on other servers" : ""))
                .accessibilityLabel("Server: \(server.displayTitle), \(server.snapshot.phase.rawValue)")
                .accessibilityHint("Shows servers and server actions")
                .accessibilityIdentifier("serverMenu")
                if server.snapshot.phase == .disconnected {
                    Button("Reconnect") { Task { await server.session?.reconnect() } }
                        .controlSize(.small).tint(.orange)
                        .help("Connect to \(server.displayTitle) again")
                }
                if let parts = model.conversationTitleParts {
                    if let parent = parts.parent {
                        // A thread: its room comes first, and opens the room.
                        separator
                        Button { model.selectRoom(parent.id, server: server) } label: {
                            Text(userText: parent.title).font(Self.titleFont).lineLimit(1).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help("Open \(parent.title)")
                        .layoutPriority(-1)
                    }
                    separator
                    (Text(userText: parts.title).font(Self.titleFont)
                        + Text(" · " + parts.members).font(Self.detailFont).foregroundColor(.secondary))
                        .lineLimit(1).truncationMode(.tail)
                        .layoutPriority(-1)
                }
            } else {
                Text("SideTable").font(Self.titleFont)
                Button("Add Server…") { model.showAddServer = true }.controlSize(.small)
            }
        }
        .padding(.horizontal, 6)
        .sheet(item: $detailsServer) { server in ServerDetailsView(model: model, server: server) }
        .confirmationDialog("Remove \(removingServer?.displayTitle ?? "this server")?",
                            isPresented: Binding(get: { removingServer != nil }, set: { if !$0 { removingServer = nil } })) {
            Button("Remove Server", role: .destructive) { if let removingServer { model.remove(removingServer) }; removingServer = nil }
        } message: {
            Text("Its drafts, saved conversations, downloaded media, and saved sign-ins on this Mac are deleted.")
        }
    }

    /// The system's window title font, so the path reads as the title.
    static let titleFont = Font(NSFont.titleBarFont(ofSize: 0))
    static let detailFont = Font(NSFont.systemFont(ofSize: NSFont.titleBarFont(ofSize: 0).pointSize))
    private var separator: some View {
        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
    }

    /// A native menu under the button: the server's address and status, the
    /// servers to switch to, then this server's and the list's actions.
    private func showMenu(_ server: ServerModel) {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let header = NSMenuItem()
        let title = NSMutableAttributedString(string: UserText.clean(server.displayTitle) + "\n",
            attributes: [.font: NSFont.systemFont(ofSize: 13, weight: .semibold)])
        title.append(NSAttributedString(string: server.profile.address + "\n",
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]))
        let account = server.snapshot.you.string("user_id").map { " as @" + $0 } ?? ""
        title.append(NSAttributedString(string: "● ", attributes: [.font: NSFont.systemFont(ofSize: 9), .foregroundColor: ConnectionDot.color(server.snapshot.phase)]))
        title.append(NSAttributedString(string: server.snapshot.phase.rawValue + (server.snapshot.phase == .ready ? account : ""),
            attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]))
        header.attributedTitle = title
        header.isEnabled = false
        menu.addItem(header)
        menu.addItem(.separator())
        for (index, other) in model.servers.enumerated() {
            let unread = other.listedUnread
            let item = ClosureMenuItem(title: UserText.clean(other.displayTitle) + (unread > 0 ? "  ·  \(unread) unread" : "")) { [model] in
                model.selectedServer = other.id
            }
            item.state = other.id == model.selectedServer ? .on : .off
            if index < 9 { item.keyEquivalent = String(index + 1); item.keyEquivalentModifierMask = [.command, .option] }
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Server Details…") { detailsServer = server })
        let manage = ClosureMenuItem(title: "Manage Server…") { [openWindow] in openWindow(id: "server-management", value: server.id) }
        manage.isEnabled = server.snapshot.supports("command")
        menu.addItem(manage)
        menu.addItem(ClosureMenuItem(title: "Reconnect") { Task { await server.session?.reconnect() } })
        menu.addItem(.separator())
        let add = ClosureMenuItem(title: "Add Server…") { [model] in model.showAddServer = true }
        add.keyEquivalent = "n"; add.keyEquivalentModifierMask = [.command, .shift]
        menu.addItem(add)
        menu.addItem(ClosureMenuItem(title: "Edit Server List…") { [model, openSettings] in model.settingsTab = 2; openSettings() })
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(title: "Remove “\(UserText.clean(server.displayTitle))”…") { removingServer = server })
        anchor.popUp(menu)
    }
}

/// Scroll views meet the titlebar at a line rather than a soft fade.
struct HardScrollEdges: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(.hard, for: .top)
        } else {
            content
        }
    }
}

/// The window's surfaces. On current macOS the system's window, text and
/// control backgrounds are one color, so the tones that set the sidebar,
/// titlebar and composer apart from the conversation are the app's own.
enum Surface {
    /// The conversation and members column: the system's text background.
    static let content = NSColor.textBackgroundColor
    static let sidebar = tone("SideTableSidebar", dark: 0x29292B, light: 0xE9E9EB)
    static let titlebar = tone("SideTableTitlebar", dark: 0x303032, light: 0xF5F5F6)
    /// A raised field on the conversation's surface.
    static let composer = tone("SideTableComposer", dark: 0x28282A, light: 0xF6F6F7)
    /// The lines under the titlebar and beside the sidebar: a shadow edge in
    /// dark, a hairline in light.
    static let edge = NSColor(name: "SideTableEdge") { appearance in
        NSColor.black.withAlphaComponent(appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? 0.55 : 0.14)
    }
    private static func tone(_ name: String, dark: Int, light: Int) -> NSColor {
        NSColor(name: name) { appearance in
            let value = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((value >> 16) & 0xFF) / 255, green: CGFloat((value >> 8) & 0xFF) / 255,
                           blue: CGFloat(value & 0xFF) / 255, alpha: 1)
        }
    }
}

/// The connection's state as a dot on the server's icon.
struct ConnectionDot: View {
    let phase: ConnectionPhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false
    static func color(_ phase: ConnectionPhase) -> NSColor {
        switch phase {
        case .ready, .recovering: .systemGreen
        case .disconnected, .suspended: .systemOrange
        case .signIn: .systemBlue
        case .connecting, .authenticating, .reconnecting: .systemGray
        }
    }
    private var pulses: Bool { [.connecting, .authenticating, .reconnecting].contains(phase) }
    var body: some View {
        Circle().fill(Color(nsColor: Self.color(phase)))
            .frame(width: 8, height: 8)
            .overlay(Circle().strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5).padding(-1.5))
            .opacity(pulses && dim ? 0.35 : 1)
            .onAppear { dim = false }
            .onChange(of: pulses, initial: true) { _, pulsing in
                guard pulsing, !reduceMotion else {
                    // A plain assignment leaves the repeating animation running.
                    withAnimation(.easeOut(duration: 0.2)) { dim = false }
                    return
                }
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { dim = true }
            }
            .accessibilityHidden(true)
    }
}

/// An NSMenu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    @objc private func run() { handler() }
}

/// The AppKit view behind a SwiftUI control, to open a native menu under it.
final class MenuAnchor {
    weak var view: NSView?
    func popUp(_ menu: NSMenu) {
        guard let view else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.height + 4 : -4), in: view)
    }
}

struct MenuAnchorView: NSViewRepresentable {
    let anchor: MenuAnchor
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }
    func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
}
