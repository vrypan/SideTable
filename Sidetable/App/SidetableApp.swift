import SwiftUI
import ApronCore
import AppKit
import UserNotifications
import Observation

@main
struct SidetableApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var updates = UpdateService()
    // Hosted tests must not load real accounts or touch the user's Keychain.
    @State private var model = AppModel(preview: AppRuntime.isTesting || ProcessInfo.processInfo.arguments.contains("--preview"))
    var body: some Scene {
        WindowGroup("SideTable") {
            ContentView(model: model)
                .frame(minWidth: 760, minHeight: 540)
                .onAppear { delegate.model = model; updates.start() }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onOpenURL { url in
                    model.receiveLink(url)
                    NSApp.activate(ignoringOtherApps: true)
                }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified)
        .defaultSize(width: 1160, height: 780)
        .commands {
            ServerCommands(model: model)
            CommandGroup(replacing: .appInfo) {
                Button("About SideTable") {
                    let version = Bundle.main.object(forInfoDictionaryKey: "SideTableVersion") as? String
                        ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
                    let paragraph = NSMutableParagraphStyle()
                    paragraph.alignment = .center
                    paragraph.paragraphSpacing = 6
                    let credits = NSMutableAttributedString(string: "github.com/vrypan/SideTable\nBuilt by vrypan, under the MIT license.", attributes: [
                        .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                        .paragraphStyle: paragraph,
                        .foregroundColor: NSColor.labelColor
                    ])
                    credits.addAttribute(.link, value: URL(string: "https://github.com/vrypan/SideTable")!,
                        range: (credits.string as NSString).range(of: "github.com/vrypan/SideTable"))
                    credits.addAttribute(.link, value: URL(string: "https://vrypan.net")!,
                        range: (credits.string as NSString).range(of: "vrypan", options: .backwards))
                    credits.addAttribute(.link, value: URL(string: "https://github.com/vrypan/SideTable/blob/main/LICENSE")!,
                        range: (credits.string as NSString).range(of: "MIT license"))
                    NSApp.orderFrontStandardAboutPanel(options: [.applicationVersion: version, .credits: credits])
                }
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { updates.checkForUpdates() }
                    .disabled(!updates.canCheckForUpdates)
            }
            CommandGroup(after: .help) {
                Button("Copy Diagnostics") {
                    Task {
                        let report = await DiagnosticLog.shared.snapshot()
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(report, forType: .string)
                    }
                }
            }
            CommandGroup(after: .newItem) {
                Button("Open Link…") { model.openLinkText = ""; model.showOpenLink = true }.keyboardShortcut("l")
                Button("Jump to Conversation…") { model.showJump = true }.keyboardShortcut("k")
                Button("Previous Room") { model.selectAdjacentRoom(forward: false) }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(model.adjacentRoom(forward: false) == nil)
                Button("Next Room") { model.selectAdjacentRoom(forward: true) }
                    .keyboardShortcut("]", modifiers: .command)
                    .disabled(model.adjacentRoom(forward: true) == nil)
                Button("Previous Thread") { model.selectAdjacentThread(forward: false) }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(model.adjacentThread(forward: false) == nil)
                Button("Next Thread") { model.selectAdjacentThread(forward: true) }
                    .keyboardShortcut(.downArrow, modifiers: .command)
                    .disabled(model.adjacentThread(forward: true) == nil)
                Button("Find in Loaded Messages…") { model.showFind.toggle() }.keyboardShortcut("f")
            }
        }
        WindowGroup("Manage Server", id: "server-management", for: UUID.self) { $serverID in
            ServerManagementWindow(model: model, serverID: serverID)
        }
        .defaultSize(width: 560, height: 650)
        .windowResizability(.contentSize)
        Settings { SettingsView(model: model, updates: updates) }
    }
}

struct ServerCommands: Commands {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Commands {
        CommandMenu("Servers") {
            Button("Add Server…") { model.showAddServer = true }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Edit Server List…") { model.settingsTab = 2; openSettings() }
            if !model.servers.isEmpty {
                Divider()
                ForEach(Array(model.servers.enumerated()), id: \.element.id) { index, server in
                    let item = Toggle(isOn: Binding(get: { model.selectedServer == server.id }, set: { if $0 { model.selectedServer = server.id } })) {
                        Text(userText: "\(server.displayTitle) — \(server.profile.address)")
                    }
                    if index < 9 { item.keyboardShortcut(KeyEquivalent(Character(String(index + 1))), modifiers: [.command, .option]) }
                    else { item }
                }
            }
            Divider()
            Button("Manage Server…") {
                if let server = model.current { openWindow(id: "server-management", value: server.id) }
            }.disabled(model.current?.snapshot.supports("command") != true)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var model: AppModel? {
        didSet {
            if model !== oldValue {
                dockBadge = model.map { DockBadgeController(model: $0) }

            }
            guard connectionMonitor == nil, let model, !model.preview else { return }
            connectionMonitor = ConnectionMonitor { [weak model] available in
                model?.setConnectionAvailable(available)
            }
        }
    }
    private var dockBadge: DockBadgeController?
    private var connectionMonitor: ConnectionMonitor?
    private var previewWindow: NSWindow?
    func applicationDidFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = self
        // Snapshots the app's real window. The stand-in window that
        // --render-preview builds sections its toolbar differently, so
        // titlebar work is checked with this one.
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--render-window"), ProcessInfo.processInfo.arguments.count > index + 1 {
            let path = ProcessInfo.processInfo.arguments[index + 1]
            let light = ProcessInfo.processInfo.arguments.contains("--preview-light")
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                guard let window = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }),
                      let frameView = window.contentView?.superview else { print("No window to render"); NSApp.terminate(nil); return }
                window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
                try? await Task.sleep(for: .seconds(1))
                frameView.layoutSubtreeIfNeeded()
                guard let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { print("Window bitmap unavailable"); NSApp.terminate(nil); return }
                frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
                if let data = bitmap.representation(using: .png, properties: [:]) {
                    let destination = FileManager.default.temporaryDirectory.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
                    do { try data.write(to: destination); print("Rendered window: \(destination.path)") } catch { print("Window render failed: \(error)") }
                }
                NSApp.terminate(nil)
            }
        }
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--render-preview"), ProcessInfo.processInfo.arguments.count > index + 1 {
            let path = ProcessInfo.processInfo.arguments[index + 1]
            let light = ProcessInfo.processInfo.arguments.contains("--preview-light")
            let narrow = ProcessInfo.processInfo.arguments.contains("--preview-narrow")
            let previewModel = AppModel(preview: true)
            if ProcessInfo.processInfo.arguments.contains("--preview-private-room"), let server = previewModel.current {
                server.snapshot.store.rooms["general"]?["private"] = .bool(true)
                server.snapshot.store.rooms["general"]?["title"] = nil
                server.snapshot.store.rooms["general"]?["description"] = .string("A private space to plan the next release.\n\nShare ideas, review designs, and keep track of decisions together.")
            }
            if ProcessInfo.processInfo.arguments.contains("--preview-mute-timers"), let server = previewModel.current {
                let now = Date()
                server.snapshot.mutedUntil = ["general": now.addingTimeInterval(3600), "development": now.addingTimeInterval(720), "design": .distantFuture]
                server.unread["development"] = 3
            }
            if ProcessInfo.processInfo.arguments.contains("--preview-unread-divider"), let server = previewModel.current {
                previewModel.readMarkers[DraftKey(server: server.id, account: server.account, room: "general")] = "1792348000000"
                server.unread["general"] = 2
            }
            if ProcessInfo.processInfo.arguments.contains("--preview-cooldown"), let server = previewModel.current {
                server.snapshot.requestCooldowns = [RequestCooldown(scope: .write, retryAt: Date().addingTimeInterval(45))]
            }
            if ProcessInfo.processInfo.arguments.contains("--preview-expanded-threads"), let server = previewModel.current {
                // The registration domain is not saved, so previews never change real settings.
                UserDefaults.standard.register(defaults: ["sidebar.expandedRooms": server.id.uuidString + "/general"])
                server.unread["release"] = 1
            }
            if ProcessInfo.processInfo.arguments.contains("--preview-thread"), let server = previewModel.current {
                previewModel.selectRoom("release", server: server, asThread: true)
            }
            if ProcessInfo.processInfo.arguments.contains("--preview-rich-composer"), let server = previewModel.current {
                previewModel.setDraft(SavedDraft(text: "Hi @maya, let’s discuss **the release** in #release.\nBring *ideas* and `code samples`."), server: server, room: "general")
            }
            let root: AnyView
            if ProcessInfo.processInfo.arguments.contains("--preview-rich-editor"), let server = previewModel.current {
                root = AnyView(MessageEditorView(message: ["message_id": .string("preview"), "body": .object([
                    "text": .string("Hi @maya, let’s discuss **the release** in #release.\nBring *ideas* and `code samples`."), "format": .string("markdown")])],
                    knownUserIDs: Set(server.snapshot.store.users.keys), referenceNames: server.composerReferenceNames,
                    contextID: "preview") { _, _ in })
            } else if ProcessInfo.processInfo.arguments.contains("--preview-external-thumbnail") {
                root = AnyView(AttachmentView(embed: ["kind": .string("link"),
                    "url": .string("https://www.youtube.com/watch?v=3EEvrTeWSTk"),
                    "og": .object(["title": .string("Sinclair ZX Spectrum 128k TV advert"), "site_name": .string("YouTube"),
                        "description": .string("I found this on an old VHS tape!"),
                        "image": .object(["url": .string("https://i.ytimg.com/vi/3EEvrTeWSTk/hqdefault.jpg")])])],
                    endpoint: URL(string: "wss://chat.example/")!, serverID: UUID(), account: "preview"))
            } else if ProcessInfo.processInfo.arguments.contains("--preview-server-management"), let server = previewModel.current {
                root = AnyView(ServerManagementView(model: previewModel, server: server))
            } else if ProcessInfo.processInfo.arguments.contains("--preview-upload-guidance"), let server = previewModel.current {
                root = AnyView(AttachmentPickerView(snapshot: server.snapshot) { _ in })
            } else if ProcessInfo.processInfo.arguments.contains("--preview-server-details"), let server = previewModel.current {
                server.snapshot.server["description"] = .string("A **shared space** for thoughtful conversations.\n\nWelcome to the team.")
                root = AnyView(ServerDetailsView(model: previewModel, server: server))
            } else if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--preview-command-line"),
                      ProcessInfo.processInfo.arguments.count > index + 1, let server = previewModel.current {
                let line = ProcessInfo.processInfo.arguments[index + 1]
                var context = CommandContext(commands: PreviewData.commands)
                if ProcessInfo.processInfo.arguments.contains("--preview-command-file") { context.files = ["new-avatar.png"] }
                let state = CommandCompletion.state(line: line, context: context, members: server.composerSuggestions(room: "general"))
                root = AnyView(VStack {
                    if let state { CommandCompletionView(state: state, selected: max(0, state.items.count - 1), context: context, line: line, maxListHeight: 560, attach: {}, detach: { _ in }) { _ in } }
                }.padding(40))
            } else if ProcessInfo.processInfo.arguments.contains("--preview-emoji-picker"), let server = previewModel.current {
                root = AnyView(EmojiPicker(store: server.emojis, favoriteScope: "preview") { _, _ in })
            } else if ProcessInfo.processInfo.arguments.contains("--preview-mute-timers") {
                root = AnyView(SidebarView(model: previewModel).frame(width: 260))
            } else if ProcessInfo.processInfo.arguments.contains("--preview-profile"), let server = previewModel.current {
                root = AnyView(UserProfileView(model: previewModel, server: server, recorded: server.snapshot.you))
            } else if ProcessInfo.processInfo.arguments.contains("--preview-room-details"), let server = previewModel.current {
                root = AnyView(RoomInformationView(model: previewModel, server: server, room: "general"))
            } else if ProcessInfo.processInfo.arguments.contains("--preview-room-editor"), let server = previewModel.current {
                root = AnyView(EditRoomView(server: server, room: "general"))
            } else if ProcessInfo.processInfo.arguments.contains("--preview-storage") || ProcessInfo.processInfo.arguments.contains("--preview-servers") {
                root = AnyView(SettingsView(model: previewModel))
            } else { root = AnyView(ContentView(model: previewModel)) }
            let view = NSHostingView(rootView: root
                .environment(\.colorScheme, light ? .light : .dark)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, light ? .light : .dark))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: narrow ? 760 : 1160, height: 740), styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.title = "SideTable Preview"; window.contentView = view
            window.toolbarStyle = .unified
            window.appearance = NSAppearance(named: light ? .aqua : .darkAqua)
            window.makeKeyAndOrderFront(nil); previewWindow = window
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                view.layoutSubtreeIfNeeded()
                let frameView = window.contentView?.superview ?? view
                guard let bitmap = frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds) else { print("Preview bitmap unavailable"); NSApp.terminate(nil); return }
                frameView.cacheDisplay(in: frameView.bounds, to: bitmap)
                if let data = bitmap.representation(using: .png, properties: [:]) {
                    let destination = FileManager.default.temporaryDirectory.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
                    do { try data.write(to: destination); print("Rendered preview: \(destination.path)") } catch { print("Preview render failed: \(error)") }
                }
                NSApp.terminate(nil)
            }
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if model?.preview != true, model?.servers.contains(where: { $0.files.values.contains { !$0.isEmpty } || $0.uploads.hasUnfinishedFiles || !$0.emojiEdits.changes.isEmpty }) == true {
            let alert = NSAlert(); alert.messageText = "Quit with unfinished changes?"
            alert.informativeText = "Draft text is saved. Pending emoji changes will be discarded, and staged or unfinished attachments will need to be selected again. Transfers stop when SideTable quits."
            alert.addButton(withTitle: "Keep SideTable Open"); alert.addButton(withTitle: "Quit")
            if alert.runModal() == .alertFirstButtonReturn { return .terminateCancel }
        }
        connectionMonitor?.stop()
        model?.saveDrafts()
        for server in model?.servers ?? [] { server.emojiEdits.reset(); server.uploads.reset() }
        return .terminateNow
    }
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let server = response.notification.request.content.userInfo["server"] as? String
        let room = response.notification.request.content.userInfo["room"] as? String
        await MainActor.run {
            guard let id = server.flatMap(UUID.init(uuidString:)), let room,
                  let model, let connection = model.servers.first(where: { $0.id == id }) else { return }
            model.selectedServer = id; model.selectRoom(room, server: connection)
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
        }
    }
}

/// Owned by the app delegate so badge updates continue without an open window.
@MainActor
final class DockBadgeController {
    private weak var model: AppModel?
    private let setBadge: (String?) -> Void
    private let authorizeBadge: () async -> Bool
    private var authorizationChecked = false

    init(model: AppModel, setBadge: @escaping (String?) -> Void = { NSApp.dockTile.badgeLabel = $0 },
         authorizeBadge: @escaping () async -> Bool = DockBadgeController.requestAuthorization) {
        self.model = model
        self.setBadge = setBadge
        self.authorizeBadge = authorizeBadge
        observeUnreadCount()
    }

    static func requestAuthorization() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        if settings.authorizationStatus == .notDetermined {
            return (try? await center.requestAuthorization(options: [.badge])) == true
        }
        return settings.badgeSetting == .enabled
    }

    private func observeUnreadCount() {
        guard let model else { return }
        let count = withObservationTracking {
            model.unreadMessageCount
        } onChange: { [weak self] in
            // Observation fires before the mutation; read the new count next turn.
            Task { @MainActor [weak self] in self?.observeUnreadCount() }
        }
        setBadge(count > 0 ? String(count) : nil)
        guard count > 0, !authorizationChecked, !model.preview else { return }
        authorizationChecked = true
        Task { @MainActor [weak self, authorizeBadge] in
            guard await authorizeBadge(), let self, let model = self.model else { return }
            // Reapply after permission is granted, using the current count: the
            // user may have read messages while the system prompt was visible.
            self.setBadge(nil)
            let current = model.unreadMessageCount
            self.setBadge(current > 0 ? String(current) : nil)
        }
    }
}
