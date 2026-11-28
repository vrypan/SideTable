import SwiftUI
import UniformTypeIdentifiers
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
    /// Rooms whose threads are shown, as "server ID/room ID", kept across launches.
    @AppStorage("sidebar.expandedRooms") private var expandedRoomsStorage = ""
    /// The user's room order, as "server ID/room ID" lines, kept across launches.
    @AppStorage("sidebar.roomOrder") private var roomOrderStorage = ""
    /// The room being dragged, and the gap it would land in: an index into
    /// the card's list, drawn as a line above that row (or below the last).
    @State private var draggedRoom: String?
    @State private var dropGap: SidebarDropGap?
    @State private var rowHeights = SidebarRowHeights()
    private var expandedRooms: Set<String> { Set(expandedRoomsStorage.split(separator: "\n").map(String.init)) }
    private func expansionKey(_ room: String, server: ServerModel) -> String { server.id.uuidString + "/" + room }
    /// Rooms in the user's order; rooms never moved keep the server's order, after them.
    private func ordered(_ rooms: [String], server: ServerModel) -> [String] {
        let prefix = server.id.uuidString + "/"
        var rank: [String: Int] = [:]
        for (index, line) in roomOrderStorage.split(separator: "\n").enumerated() where line.hasPrefix(prefix) {
            rank[String(line.dropFirst(prefix.count))] = rank[String(line.dropFirst(prefix.count))] ?? index
        }
        return rooms.enumerated().sorted { (rank[$0.element] ?? .max, $0.offset) < (rank[$1.element] ?? .max, $1.offset) }.map(\.element)
    }
    /// Moves a dropped room into the gap before `gap` (0...count) in one
    /// card's list. Nil when the room would stay where it is.
    static func moving(_ room: String, toGap gap: Int, in list: [String]) -> [String]? {
        guard let from = list.firstIndex(of: room), (0...list.count).contains(gap), gap != from, gap != from + 1 else { return nil }
        var rooms = list
        rooms.remove(at: from)
        rooms.insert(room, at: gap > from ? gap - 1 : gap)
        return rooms
    }
    private func move(_ room: String, toGap gap: Int, in list: [String], server: ServerModel) {
        guard let rooms = Self.moving(room, toGap: gap, in: list) else { return }
        // This card's rooms take their new order; other servers' and cards' entries stay.
        let prefix = server.id.uuidString + "/"
        let moved = Set(list)
        let kept = roomOrderStorage.split(separator: "\n").map(String.init).filter {
            !($0.hasPrefix(prefix) && moved.contains(String($0.dropFirst(prefix.count))))
        }
        roomOrderStorage = (kept + rooms.map { prefix + $0 }).joined(separator: "\n")
    }
    private func toggleThreads(_ room: String, server: ServerModel) {
        var rooms = expandedRooms
        let key = expansionKey(room, server: server)
        if rooms.contains(key) { rooms.remove(key) } else { rooms.insert(key) }
        expandedRoomsStorage = rooms.sorted().joined(separator: "\n")
    }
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
                let privateRooms = ordered(topLevel.filter { $0.bool("private") }.compactMap { $0.string("room_id") }, server: server)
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
                        let rooms = ordered(topLevel.filter { !$0.bool("private") }.compactMap { $0.string("room_id") }, server: server)
                        SidebarCardSection(title: "Rooms", total: unreadTotal(rooms, server: server), collapsed: $roomsCollapsed,
                                           identifier: "rooms") {
                            ForEach(Array(rooms.enumerated()), id: \.element) { index, id in
                                sidebarRoom(id, server: server, first: index == 0, list: rooms)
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
                                sidebarRoom(id, server: server, first: index == 0, list: privateRooms)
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
    /// Where a dragged room will land, as in Finder's sidebar.
    private var insertionLine: some View {
        HStack(spacing: 0) {
            Circle().strokeBorder(Color.accentColor, lineWidth: 1.5).frame(width: 6, height: 6)
            Rectangle().fill(Color.accentColor).frame(height: 2)
        }
        .padding(.leading, SidebarCard.padding).padding(.trailing, SidebarCard.padding)
        .frame(height: 6).allowsHitTesting(false)
    }
    /// A room's threads, by ID; the threads view builds their summaries.
    private func threadIDs(_ room: String, server: ServerModel) -> [String] {
        server.snapshot.store.rooms.values.filter { $0.string("parent_room_id") == room }.compactMap { $0.string("room_id") }
    }
    @ViewBuilder private func sidebarRoom(_ id: String, server: ServerModel, first: Bool, list: [String]) -> some View {
        let room = server.snapshot.store.rooms[id] ?? [:]
        let threads = threadIDs(id, server: server)
        let expanded = !threads.isEmpty && expandedRooms.contains(expansionKey(id, server: server))
        let active = model.activePanel?.serverID == server.id ? model.activePanel?.room : nil
        // A thread open inside a folded room selects the room's row instead.
        let selected = active == id || (!expanded && active.map(threads.contains) == true)
        let unread = (server.unread[id] ?? 0) + threads.reduce(0) { $0 + (server.unread[$1] ?? 0) }
        SidebarCardRow(selected: selected, divider: !first) {
            HStack(spacing: 8) {
                Button {
                    model.selectRoom(id, server: server)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: room.bool("private") ? "lock" : "number").foregroundStyle(.secondary).frame(width: SidebarCard.iconWidth)
                        if let participants = server.participants(id) {
                            ParticipantAvatars(participants: participants, server: server)
                        }
                        Text(userText: server.title(id)).lineLimit(1).fontWeight(unread > 0 ? .semibold : .regular)
                        Spacer(minLength: 4)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).accessibilityIdentifier("sidebarRoom-" + id)
                .accessibilityValue("\(unread) unread")
                RoomMuteIndicator(snapshot: server.snapshot, room: id)
                if !threads.isEmpty {
                    // Only this opens or closes the room's threads; selecting never does.
                    Button { withAnimation(.easeInOut(duration: 0.2)) { toggleThreads(id, server: server) } } label: {
                        HStack(spacing: 3) {
                            Text(String(threads.count)).font(.system(size: 11).monospacedDigit())
                            Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                                .rotationEffect(.degrees(expanded ? 90 : 0))
                        }
                        .foregroundStyle(.secondary).padding(.horizontal, 4).frame(minHeight: 18).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(expanded ? "Hide threads" : "Show \(threads.count) \(threads.count == 1 ? "thread" : "threads")")
                    .accessibilityLabel(expanded ? "Hide threads" : "Show threads")
                    .accessibilityValue("\(threads.count) threads")
                    .accessibilityIdentifier("roomThreads-" + id)
                }
                if unread > 0 {
                    SidebarCountBadge(count: unread, color: .accentColor).accessibilityIdentifier("unreadBadge-" + id)
                }
            }
        }
        .modifier(RoomContextMenu(model: model, server: server, room: id, isThread: false))
        .background(GeometryReader { geometry in
            Color.clear.onAppear { rowHeights.values[id] = geometry.size.height }
                .onChange(of: geometry.size.height) { rowHeights.values[id] = $1 }
        })
        // Drag a room between others to reorder its card; a line marks the gap.
        .onDrag {
            draggedRoom = id
            let provider = NSItemProvider()
            provider.registerDataRepresentation(forTypeIdentifier: UTType.sidetableRoom.identifier, visibility: .ownProcess) { done in
                done(Data(id.utf8), nil); return nil
            }
            return provider
        } preview: {
            Label(server.title(id), systemImage: room.bool("private") ? "lock" : "number")
                .padding(6).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .onDrop(of: [.sidetableRoom], delegate: SidebarRoomDrop(
            room: id, list: list, height: { rowHeights.values[id] ?? 34 }, dragged: $draggedRoom, gap: $dropGap
        ) { dragged, gap in
            withAnimation(.easeInOut(duration: 0.2)) { move(dragged, toGap: gap, in: list, server: server) }
        })
        .overlay(alignment: .top) {
            if let gap = dropGap, gap.list == list, list.indices.contains(gap.index), list[gap.index] == id { insertionLine.offset(y: -1) }
        }
        .overlay(alignment: .bottom) {
            if let gap = dropGap, gap.list == list, gap.index == list.count, list.last == id { insertionLine.offset(y: 1) }
        }
        if expanded {
            SidebarThreadsView(model: model, server: server, parent: id)
                .id(server.id.uuidString + "/" + server.account + "/" + id)
        }
    }
}

/// The gap a dragged room would land in, and the row that showed it.
struct SidebarDropGap: Equatable {
    let list: [String]
    let index: Int
    let owner: String
}

/// Row heights, written during layout and read while dragging. A
/// reference, so recording them causes no further updates.
final class SidebarRowHeights { var values: [String: CGFloat] = [:] }

/// Drops on a room row: the upper half is the gap above it, the lower half
/// the gap below. Only rooms dragged from this sidebar are accepted.
struct SidebarRoomDrop: DropDelegate {
    let room: String
    let list: [String]
    let height: () -> CGFloat
    @Binding var dragged: String?
    @Binding var gap: SidebarDropGap?
    let perform: (String, Int) -> Void

    private func target(_ info: DropInfo) -> Int? {
        guard let dragged, list.contains(dragged), let index = list.firstIndex(of: room) else { return nil }
        let gap = info.location.y < height() / 2 ? index : index + 1
        // The room's own gaps would leave it where it is.
        return SidebarView.moving(dragged, toGap: gap, in: list) == nil ? nil : gap
    }
    func validateDrop(info: DropInfo) -> Bool { dragged.map(list.contains) == true }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        let index = target(info)
        // Show the gap above the next row rather than below this one.
        gap = index.map { SidebarDropGap(list: list, index: $0, owner: room) }
        return DropProposal(operation: index == nil ? .forbidden : .move)
    }
    func dropExited(info: DropInfo) {
        // The next row may already have taken over the gap.
        if gap?.owner == room { gap = nil }
    }
    func performDrop(info: DropInfo) -> Bool {
        defer { gap = nil; dragged = nil }
        guard let dragged, let index = target(info) else { return false }
        perform(dragged, index)
        return true
    }
}

extension UTType {
    /// Private to the app: a room row being reordered.
    static let sidetableRoom = UTType(exportedAs: "chat.sidetable.mac.room")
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
