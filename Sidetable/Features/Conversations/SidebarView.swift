import SwiftUI
import AppKit
import ApronCore

struct SidebarView: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @State private var browse = false
    @State private var create = false
    @State private var signingOut = false
    @State private var detailsServer: ServerModel?
    @State private var removingServer: ServerModel?
    @Environment(\.openSettings) private var openSettings
    @AppStorage("sidebar.roomsCollapsed") private var roomsCollapsed = false
    @AppStorage("sidebar.privateRoomsCollapsed") private var privateRoomsCollapsed = false
    @AppStorage("sidebar.threadsCollapsed") private var threadsCollapsed = false
    /// Right-click on the server header: switch servers and manage the current one.
    @ViewBuilder private var serverHeaderMenu: some View {
        ForEach(model.servers) { server in
            Toggle(isOn: Binding(get: { model.selectedServer == server.id }, set: { if $0 { model.selectedServer = server.id } })) {
                let unread = server.unread.values.reduce(0, +)
                Text(userText: server.displayTitle + (unread > 0 ? " · \(unread) unread" : ""))
            }
        }
        Divider()
        if let server = model.current {
            Button("Server Details…") { detailsServer = server }
            Button("Manage Server…") { openWindow(id: "server-management", value: server.id) }
                .disabled(!server.snapshot.supports("command"))
        }
        Button("Add Server…") { model.showAddServer = true }
        Button("Edit Server List…") { model.settingsTab = 2; openSettings() }
        if let server = model.current {
            Divider()
            Button("Remove “\(server.displayTitle)”…", role: .destructive) { removingServer = server }
        }
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                if let server = model.current {
                    Button { detailsServer = server } label: {
                        AvatarView(name: server.displayTitle, size: 28, source: server.serverAvatar, endpoint: URL(string: server.profile.address), cache: server.avatars)
                    }.buttonStyle(.plain).help("Server details").accessibilityLabel("Server details")
                }
                VStack(alignment: .leading, spacing: 5) {
                    Text(userText: model.current?.displayTitle ?? "SideTable").font(.headline).lineLimit(1)
                    if let server = model.current {
                        Text(userText: server.profile.address).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        Label(server.snapshot.phase.rawValue, systemImage: server.snapshot.phase == .ready ? "circle.fill" : "circle.dotted")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Button { model.showAddServer = true } label: { Image(systemName: "plus") }.buttonStyle(.plain).help("Add Server")
            }.padding(16)
            .contentShape(Rectangle())
            .contextMenu { serverHeaderMenu }
            .confirmationDialog("Remove \(removingServer?.displayTitle ?? "this server")?", isPresented: Binding(get: { removingServer != nil }, set: { if !$0 { removingServer = nil } })) {
                Button("Remove Server", role: .destructive) { if let removingServer { model.remove(removingServer) }; removingServer = nil }
            } message: {
                Text("Its drafts, saved conversations, downloaded media, and saved sign-ins on this Mac are deleted.")
            }
            Divider()
            if let server = model.current {
                if [.signIn, .authenticating].contains(server.snapshot.phase), !model.panels.isEmpty {
                    Button("Sign In…") { model.showServerSignIn = true }.padding(8)
                }
                let topLevel = server.rooms.filter { $0.string("parent_room_id") == nil }
                let privateRooms = topLevel.filter { $0.bool("private") }.compactMap { $0.string("room_id") }
                ScrollView {
                    VStack(spacing: 8) {
                        Button { model.showJump = true } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "magnifyingglass").frame(width: SidebarCard.iconWidth)
                                Text("Jump to conversation…").lineLimit(1)
                                Spacer(minLength: 0)
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, SidebarCard.padding).frame(height: 30)
                            .background(SidebarCardBackground())
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).padding(.horizontal, SidebarCard.inset)
                        .help("Jump to conversation (⌘K)")
                        let rooms = topLevel.filter { !$0.bool("private") }.compactMap { $0.string("room_id") }
                        SidebarCardSection(title: "Rooms", total: unreadTotal(rooms, server: server), collapsed: $roomsCollapsed,
                                           identifier: "rooms") {
                            ForEach(Array(rooms.enumerated()), id: \.element) { index, id in
                                sidebarRoom(id, server: server, first: index == 0)
                            }
                        } accessory: {
                            if server.snapshot.supports("rooms") {
                                Menu {
                                    Button("Browse Rooms…") { browse = true }
                                    Button("New Room…") { create = true }
                                } label: { Image(systemName: "plus").font(.system(size: 11, weight: .semibold)) }
                                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                                    .foregroundStyle(.secondary).help("Browse or create rooms")
                                    .accessibilityLabel("Room actions")
                            }
                        }
                        // The open room's threads have a card of their own, below the
                        // rooms, so choosing another room never moves the room rows.
                        if let parent = server.selectedRoom {
                            // Only IDs here; the threads view builds the summaries.
                            let threads = server.snapshot.store.rooms.values
                                .filter { $0.string("parent_room_id") == parent }.compactMap { $0.string("room_id") }
                            if !threads.isEmpty {
                                SidebarCardSection(title: "Threads in " + server.title(parent),
                                                   total: threads.reduce(0) { $0 + (server.unread[$1] ?? 0) },
                                                   collapsed: $threadsCollapsed, identifier: "threads") {
                                    SidebarThreadsView(model: model, server: server, parent: parent)
                                        .id(server.id.uuidString + "/" + server.account + "/" + parent)
                                }
                            }
                        }
                    }
                    .padding(.vertical, 10)
                }
                // Private rooms stay at the bottom, above the account, and scroll
                // on their own when there are many.
                if !privateRooms.isEmpty {
                    SidebarCardSection(title: "Private Rooms", total: unreadTotal(privateRooms, server: server),
                                       collapsed: $privateRoomsCollapsed, identifier: "privateRooms") {
                        let rows = VStack(spacing: 0) {
                            ForEach(Array(privateRooms.enumerated()), id: \.element) { index, id in
                                sidebarRoom(id, server: server, first: index == 0)
                            }
                        }
                        if privateRooms.count > 6 { ScrollView { rows }.frame(height: 228) } else { rows }
                    }
                    .padding(.bottom, 10)
                }
                Divider()
                HStack(spacing: 10) {
                    let profile = UserProfile(recorded: server.snapshot.you, store: server.snapshot.store)
                    UserProfileButton(model: model, server: server, recorded: server.snapshot.you) {
                        HStack(spacing: 10) {
                            AvatarView(name: profile.name, size: 30, source: profile.avatar, endpoint: URL(string: server.profile.address), cache: server.avatars)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(userText: server.snapshot.you.string("user_id") == nil ? "Not signed in" : profile.name).font(.callout.weight(.medium)).lineLimit(1)
                                Text(userText: profile.status?.capitalized ?? "Account").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }.disabled(server.snapshot.you.string("user_id") == nil)
                    Spacer(minLength: 0)
                    Menu {
                    if server.snapshot.supports("status") {
                        Button("Online") { model.perform("me", params: ["status": .string("online")], server: server) }
                        ForEach(server.snapshot.server.strings("status"), id: \.self) { value in
                            Button(value == "dnd" ? "Do Not Disturb" : value.capitalized) { model.perform("me", params: ["status": .string(value)], server: server) }
                        }
                        Menu("Pause Notifications") {
                            Button("For One Hour") { model.perform("status", params: ["mute": .number(3600)], server: server) }
                            Button("Until Resumed") { model.perform("status", params: ["mute": .bool(true)], server: server) }
                            Button("Resume") { model.perform("status", params: ["mute": .bool(false)], server: server) }
                        }
                        Divider()
                    }
                    Button("Reconnect") { Task { await server.session?.reconnect() } }
                    Button("Sign Out…", role: .destructive) { signingOut = true }
                    } label: { Image(systemName: "ellipsis").accessibilityLabel("Account options") }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 26).help("Account options")
                }.padding(14)
                .confirmationDialog("Sign out and remove this account’s saved drafts? Its sign-in stays saved, so you can continue as this account later.", isPresented: $signingOut) {
                    Button("Sign Out", role: .destructive) { model.signOut(server) }
                }
                .sheet(item: $detailsServer) { server in ServerDetailsView(model: model, server: server) }
        .sheet(isPresented: $browse) { BrowseRoomsView(model: model, server: server) }
                .sheet(isPresented: $create) { NewRoomView(model: model, server: server, parent: nil) }
            } else { Spacer() }
        }
    }
    /// A card's total: its rooms' unread messages and their threads'.
    private func unreadTotal(_ rooms: [String], server: ServerModel) -> Int {
        let ids = Set(rooms)
        let threads = server.snapshot.store.rooms.values.filter { ids.contains($0.string("parent_room_id") ?? "") }
            .compactMap { $0.string("room_id") }
        return (rooms + threads).reduce(0) { $0 + (server.unread[$1] ?? 0) }
    }
    @ViewBuilder private func sidebarRoom(_ id: String, server: ServerModel, first: Bool) -> some View {
        let room = server.snapshot.store.rooms[id] ?? [:]
        let selected = model.activePanel?.serverID == server.id && model.activePanel?.room == id
        SidebarCardRow(selected: selected, divider: !first) {
            Button {
                model.selectRoom(id, server: server)
            } label: { roomRow(room, server: server).contentShape(Rectangle()) }
                .buttonStyle(.plain).accessibilityIdentifier("sidebarRoom-" + id)
                .accessibilityValue("\(server.unread[id] ?? 0) unread")
        }
        .modifier(RoomContextMenu(model: model, server: server, room: id, isThread: false))
    }
    private func roomRow(_ room: JSONObject, server: ServerModel) -> some View {
        let id = room.string("room_id") ?? ""
        let unread = server.unread[id] ?? 0
        return HStack(spacing: 8) {
            Image(systemName: room.bool("private") ? "lock" : "number").foregroundStyle(.secondary).frame(width: SidebarCard.iconWidth)
            if let participants = server.participants(id) {
                ParticipantAvatars(participants: participants, server: server)
            }
            Text(userText: server.title(id)).lineLimit(1).fontWeight(unread > 0 ? .semibold : .regular)
            Spacer(minLength: 4)
            RoomMuteIndicator(snapshot: server.snapshot, room: id)
            if unread > 0 {
                SidebarCountBadge(count: unread, color: .accentColor).accessibilityIdentifier("unreadBadge-" + id)
            }
        }
    }
}

/// Scotty's sidebar cards: a faint fill without a border, like a group in
/// System Settings, inset from the sidebar's edges. Rows inside are
/// separated by hairlines that start at the text column, and the
/// selection is an accent border around a faint accent fill.
enum SidebarCard {
    static let inset: CGFloat = 10
    static let radius: CGFloat = 8
    /// Content padding inside a card, and the icon column's width.
    static let padding: CGFloat = 10
    static let iconWidth: CGFloat = 18
    /// Where row text starts, so it lines up with the card's title.
    static let textInset = padding + iconWidth + 8
    static let headerHeight: CGFloat = 38
}

struct SidebarCardBackground: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: SidebarCard.radius, style: .continuous)
        // In dark mode a lighter card leaves light text short of contrast, so
        // cards darken the sidebar, with a faint highlight along the top.
        if scheme == .dark {
            shape.fill(Color.black.opacity(0.22))
                .overlay(shape.strokeBorder(Color.white.opacity(0.05), lineWidth: 1)
                    .mask(LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: UnitPoint(x: 0.5, y: 0.25))))
        } else {
            shape.fill(Color.primary.opacity(0.05))
        }
    }
}

/// A count in a capsule, like an unread count in Mail's sidebar.
struct SidebarCountBadge: View {
    let count: Int
    var color: Color = .secondary
    var body: some View {
        Text(count > 999 ? "999+" : String(count))
            .font(.system(size: 11, weight: .semibold).monospacedDigit())
            .foregroundStyle(color)
            .padding(.horizontal, 6).frame(minWidth: 18, minHeight: 18)
            .background(color.opacity(0.2), in: Capsule())
            .fixedSize()
    }
}

/// A card that folds to its heading, which shows its total on the side.
struct SidebarCardSection<Content: View, Accessory: View>: View {
    let title: String
    let total: Int
    @Binding var collapsed: Bool
    let identifier: String
    @ViewBuilder let content: () -> Content
    /// Controls on the heading, before its total, such as a menu of actions.
    @ViewBuilder var accessory: () -> Accessory
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovered = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { collapsed.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .rotationEffect(.degrees(collapsed ? 0 : 90)).foregroundStyle(.secondary)
                            .frame(width: SidebarCard.iconWidth)
                        Text(userText: title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(maxHeight: .infinity).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue((collapsed ? "Collapsed" : "Expanded") + (total > 0 ? ", \(total) unread" : ""))
                .accessibilityHint(collapsed ? "Expands the section" : "Collapses the section")
                .accessibilityIdentifier("sidebarSection-" + identifier)
                accessory()
                if total > 0 { SidebarCountBadge(count: total, color: collapsed ? .accentColor : .secondary) }
            }
            .padding(.horizontal, SidebarCard.padding).frame(height: SidebarCard.headerHeight)
            .background(collapsed && hovered ? Color.primary.opacity(0.05) : .clear)
            .onHover { hovered = $0 }
            if !collapsed {
                VStack(spacing: 0) { content() }
                    .padding(.bottom, 4)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .background(SidebarCardBackground())
        .clipShape(RoundedRectangle(cornerRadius: SidebarCard.radius, style: .continuous))
        .padding(.horizontal, SidebarCard.inset)
    }
}

extension SidebarCardSection where Accessory == EmptyView {
    init(title: String, total: Int, collapsed: Binding<Bool>, identifier: String, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, total: total, collapsed: collapsed, identifier: identifier, content: content, accessory: { EmptyView() })
    }
}

/// A row in a card: the hairline above it, its hover fill, and the
/// selection, which spans the card from side to side.
struct SidebarCardRow<Content: View>: View {
    let selected: Bool
    var divider = true
    /// Extra leading space, such as for threads under their room.
    var indent: CGFloat = 0
    @ViewBuilder let content: () -> Content
    @State private var hovered = false

    var body: some View {
        content()
            .padding(.leading, SidebarCard.padding + indent).padding(.trailing, SidebarCard.padding)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .top) {
                // The hairline starts at the text column, so icons stand in an unbroken column.
                if divider && !selected {
                    Rectangle().fill(Color.primary.opacity(0.06)).frame(height: 1)
                        .padding(.leading, SidebarCard.textInset + indent)
                }
            }
            .background {
                let shape = RoundedRectangle(cornerRadius: SidebarCard.radius - 1, style: .continuous)
                if selected {
                    shape.inset(by: 0.75).fill(Color.accentColor.opacity(0.12))
                        .overlay(shape.inset(by: 0.75).stroke(Color.accentColor, lineWidth: 1.5))
                } else if hovered {
                    shape.fill(Color.primary.opacity(0.05))
                }
            }
            .onHover { hovered = $0 }
    }
}
