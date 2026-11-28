import CryptoKit
import ApronCore
import AppKit
import Observation

@MainActor @Observable
final class ServerModel: Identifiable {
    let id: UUID
    var profile: ServerProfile
    var snapshot = SessionSnapshot() {
        didSet {
            cacheRevision = UUID()
            if let endpoint = URL(string: profile.address) {
                emojis.configure(server: snapshot.server, account: snapshot.you.string("user_id"), endpoint: endpoint)
            }
        }
    }
    private var acknowledgedProtocolVersions: Set<Double> = []
    var protocolWarning: String? {
        guard let version = ApronProtocol.validVersion(snapshot.server["apron"]),
              !acknowledgedProtocolVersions.contains(version),
              let warning = ApronProtocol.compatibilityWarning(snapshot.server["apron"]) else { return nil }
        return profile.address + "\n\n" + warning
    }
    func acknowledgeProtocolWarning() {
        if let version = ApronProtocol.validVersion(snapshot.server["apron"]) {
            acknowledgedProtocolVersions.insert(version)
        }
    }
    let emojis = CustomEmojiStore()
    var selectedRoom: String?
    let uploads = UploadCoordinator()
    let emojiEdits: EmojiEditQueue
    let avatars = AvatarCache()
    let terminalWindows = TerminalWindows()
    var pending: [PendingMessage] { uploads.messages }
    var unread: [String: Int] = [:]
    var liveMessageCounts: [String: Int] = [:]
    var files: [String: [StagedFile]] = [:]
    var error: String?
    let connection: ServerConnection
    var busy: Bool { connection.busy }
    var cached = false
    @ObservationIgnored var connectedAccount: String?
    var session: ApronSession? {
        get { connection.session }
        set { connection.session = newValue }
    }
    @ObservationIgnored private(set) var cacheRevision = UUID()
    @ObservationIgnored var roomLoads: [String: UUID] = [:]
    /// Saved history handed to the next session this server starts, then discarded.
    @ObservationIgnored var historySeed: HistorySeed?
    @ObservationIgnored var lastTyping: [String: Date] = [:]
    /// Room-less notices dismissed in this app session, by sender and text.
    var dismissedNotices: Set<String> = []
    static func noticeKey(_ notice: Notice) -> String {
        (notice.record.object("from").string("user_id") ?? "") + "\n" + (notice.record.object("body").string("text") ?? "")
    }
    /// Dismissed welcomes, remembered across launches: "server ID/digest" lines,
    /// oldest first. A digest, so no server text is kept in preferences.
    static let dismissedGreetingsKey = "notices.dismissedGreetings"
    @ObservationIgnored var noticeDefaults: UserDefaults? = .standard
    @ObservationIgnored private lazy var dismissedGreetings: Set<String> = Set(
        (noticeDefaults?.string(forKey: Self.dismissedGreetingsKey) ?? "").split(separator: "\n").map(String.init))
    private func greetingLine(_ notice: Notice) -> String {
        let digest = SHA256.hash(data: Data(Self.noticeKey(notice).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return id.uuidString + "/" + digest
    }
    func isDismissed(_ notice: Notice) -> Bool {
        dismissedNotices.contains(Self.noticeKey(notice)) || (notice.greeting && dismissedGreetings.contains(greetingLine(notice)))
    }
    /// Hides the notice for this app session. A welcome stays hidden across
    /// launches until the server changes its text; a later notice, such as an
    /// error, is not remembered, so the same error can be shown again.
    func dismiss(_ notice: Notice) {
        dismissedNotices.insert(Self.noticeKey(notice))
        guard notice.greeting, let noticeDefaults else { return }
        let line = greetingLine(notice), prefix = id.uuidString + "/"
        var lines = (noticeDefaults.string(forKey: Self.dismissedGreetingsKey) ?? "").split(separator: "\n").map(String.init)
        guard !lines.contains(line) else { return }
        lines.append(line)
        // Keep the latest few per server; older texts are no longer sent.
        let mine = lines.filter { $0.hasPrefix(prefix) }
        if mine.count > 20 { let drop = Set(mine.dropLast(20)); lines.removeAll { drop.contains($0) } }
        noticeDefaults.set(lines.joined(separator: "\n"), forKey: Self.dismissedGreetingsKey)
        dismissedGreetings = Set(lines)
    }
    init(_ profile: ServerProfile, connection: ServerConnection = ServerConnection()) { self.connection = connection; self.profile = profile; id = profile.id; emojiEdits = EmojiEditQueue(uploads: uploads) }
    var displayTitle: String { snapshot.server.string("title") ?? profile.address }
    var serverDescription: String? { snapshot.server.string("description") }
    var serverAvatar: String? { snapshot.server.string("avatar") }
    var account: String { snapshot.you.string("user_id") ?? profile.accountID ?? "signed-out" }
    /// Lists every visible row and composer reads. Each snapshot replaces them, so
    /// they are derived once per snapshot and account rather than once per view.
    @ObservationIgnored private var derived = Derived()
    private struct Derived {
        var revision: UUID?
        var account: String?
        var rooms: [JSONObject]?
        var referenceNames: [String: String]?
        var titles: [String: String] = [:]
        var suggestions: [String: [ComposerSuggestion]] = [:]
        var threads: [String: [String]]?
    }
    /// Callers still observe the snapshot, so they update when it changes.
    private func currentDerived() -> Derived {
        let account = account
        if derived.revision != cacheRevision || derived.account != account {
            derived = Derived(revision: cacheRevision, account: account)
        }
        return derived
    }
    var rooms: [JSONObject] {
        if let rooms = currentDerived().rooms { return rooms }
        let rooms = snapshot.store.rooms.values.filter { snapshot.store.joined.contains($0.string("room_id") ?? "") || $0.string("parent_room_id") != nil }
            .map { (title($0.string("room_id") ?? ""), $0) }
            .sorted { lhs, rhs in
                // Dictionary order varies by launch; equal titles fall back to the room ID.
                let order = lhs.0.localizedStandardCompare(rhs.0)
                return order == .orderedSame ? (lhs.1.string("room_id") ?? "") < (rhs.1.string("room_id") ?? "") : order == .orderedAscending
            }
            .map(\.1)
        derived.rooms = rooms
        return rooms
    }
    /// A room's threads at any depth, by ID. Built once per snapshot: the sidebar asks for
    /// every room on each render.
    func threadIDs(of room: String) -> [String] {
        if let threads = currentDerived().threads { return threads[room] ?? [] }
        var threads: [String: [String]] = [:]
        // Threads may nest (§4.2); each is listed under its top-level room.
        let store = snapshot.store
        for record in store.rooms.values {
            guard record.string("parent_room_id") != nil, let id = record.string("room_id") else { continue }
            threads[store.topLevelRoom(of: id), default: []].append(id)
        }
        derived.threads = threads
        return threads[room] ?? []
    }
    /// Unread messages in conversations the sidebar lists: joined top-level
    /// rooms and their threads. Counts shown outside the sidebar use this, so
    /// they never include a message that no row accounts for, such as one in
    /// a thread of a room that is not joined.
    var listedUnread: Int {
        guard !unread.isEmpty else { return 0 }
        return rooms.reduce(0) { total, room in
            guard room.string("parent_room_id") == nil, let id = room.string("room_id") else { return total }
            return threadIDs(of: id).reduce(total + (unread[id] ?? 0)) { $0 + (unread[$1] ?? 0) }
        }
    }
    var composerReferenceNames: [String: String] {
        if let names = currentDerived().referenceNames { return names }
        var names = Dictionary(uniqueKeysWithValues: Set(snapshot.store.users.keys).union(snapshot.store.aliases.keys).map {
            ("@" + $0, snapshot.store.displayName(["user_id": .string($0)]))
        })
        if snapshot.supports("rooms") {
            for id in snapshot.store.rooms.keys { names["#" + id] = title(id) }
        }
        derived.referenceNames = names
        return names
    }
    /// The latest `ext:command_list` result, for the account that requested it.
    struct CommandListing { let account: String; let commands: [ServerCommand]; let loaded: Date }
    var commandListing: CommandListing?
    @ObservationIgnored var commandListingTask: Task<Void, Never>?
    @ObservationIgnored var commandListingFailedAt: Date?

    /// The listed commands for this account, while the server advertises them.
    var commands: [ServerCommand] {
        guard snapshot.supports("command"), snapshot.supports("ext:command_list"),
              let listing = commandListing, listing.account == account else { return [] }
        return listing.commands
    }

    /// Member and room completions for a conversation's composer.
    func composerSuggestions(room: String) -> [ComposerSuggestion] {
        if let suggestions = currentDerived().suggestions[room] { return suggestions }
        let members = (snapshot.store.members[room] ?? []).sorted().map { id in
            let name = snapshot.store.displayName(["user_id": .string(id)])
            return ComposerSuggestion(insertion: "@" + id, label: name + " · @" + id, search: name + " " + id)
        }
        let rooms = snapshot.store.rooms.keys.sorted().map { id in
            let title = title(id)
            return ComposerSuggestion(insertion: "#" + id, label: "#" + title, search: title + " " + id)
        }
        derived.suggestions[room] = members + rooms
        return members + rooms
    }
    func roomReferenceNames(in text: String) -> [String: String] {
        guard snapshot.supports("rooms") else { return [:] }
        return Dictionary(uniqueKeysWithValues: RoomReferenceDisplay.ids(in: text).compactMap { id in
            snapshot.store.rooms[id] == nil ? nil : (id, title(id))
        })
    }
    func title(_ room: String) -> String {
        if let title = currentDerived().titles[room] { return title }
        let title: String
        if let name = snapshot.store.rooms[room]?.string("title"), !name.isEmpty { title = name }
        else if let participants = participants(room) { title = participants.map(\.name).joined(separator: ", ") }
        else { title = room.isEmpty ? "Conversation" : room }
        derived.titles[room] = title
        return title
    }
    /// An untitled private room is named after its other members; a room with
    /// only the current account falls back to that account.
    func participants(_ room: String) -> [UserProfile]? {
        let store = snapshot.store
        guard let record = store.rooms[room], record.bool("private"), record.string("title")?.isEmpty != false,
              let members = store.members[room], !members.isEmpty else { return nil }
        let others = members.filter { $0 != account }
        return (others.isEmpty ? members : others)
            .map { UserProfile(recorded: ["user_id": .string($0)], store: store) }
            .sorted { lhs, rhs in
                let order = lhs.name.localizedStandardCompare(rhs.name)
                return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
            }
    }
    func reconcileConversationCounts() {
        guard snapshot.phase == .ready, !cached else { return }
        let store = snapshot.store
        let available = Set(store.rooms.keys.filter { room in
            if store.joined.contains(room) { return true }
            // Threads can be loaded without joining them, but disappear with
            // their parent when access to that conversation is removed.
            return store.rooms[room]?.string("parent_room_id").map { store.rooms[$0] != nil } ?? false
        })
        unread = unread.filter { available.contains($0.key) }
        liveMessageCounts = liveMessageCounts.filter { available.contains($0.key) }
    }
}

extension RecordStore {
    /// The room a thread belongs under in a list: its outermost known parent.
    /// A room that is not a thread is its own.
    func topLevelRoom(of room: String) -> String {
        var current = room
        // Bounded, in case records ever name each other as parents.
        for _ in 0..<16 {
            guard let parent = rooms[current]?.string("parent_room_id"), parent != current else { break }
            current = parent
        }
        return current
    }
}
