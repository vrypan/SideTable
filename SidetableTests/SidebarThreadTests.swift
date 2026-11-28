import Testing
import ApronCore
@testable import Sidetable

@Test func sidebarThreadsUseNumericActivityAndLoadedMessages() {
    var store = RecordStore()
    store.rooms = [
        "old": ["room_id": .string("old"), "parent_room_id": .string("parent"), "latest_log_id": .string("9"), "title": .string("A")],
        "recent": ["room_id": .string("recent"), "parent_room_id": .string("parent"), "latest_log_id": .string("100"), "title": .string("Z"), "description": .string("A **useful**\nsummary")],
        "other": ["room_id": .string("other"), "parent_room_id": .string("elsewhere"), "latest_log_id": .string("999")]
    ]
    #expect(SidebarThread.entries(store: store, parent: "parent", unread: [:]).map(\.id) == ["recent", "old"])
    store.messages["101"] = ["message_id": .string("101"), "log_id": .string("101"), "room_id": .string("old"), "from": .object(["user_id": .string("ada")]), "body": .object(["text": .string("New reply")])]
    let entries = SidebarThread.entries(store: store, parent: "parent", unread: ["old": 2])
    #expect(entries.map(\.id) == ["old", "recent"])
    #expect(entries[0].unread == 2)
    #expect(entries.map(\.title) == ["A", "Z"])
}

@Test func sidebarThreadGroupsKeepSelectedAndUnreadVisibleInActivityOrder() {
    let entries = (0..<9).map { SidebarThread(id: String($0), title: "Thread", activity: UInt64(10 - $0), unread: $0 == 7 ? 3 : 0) }
    let groups = SidebarThread.groups(entries, selected: "6")
    #expect(groups.recent.map(\.id) == ["0", "1", "2", "3", "6", "7"])
    #expect(groups.older.map(\.id) == ["4", "5", "8"])
    // With the other threads shown, the selected one stays where it is.
    let shown = SidebarThread.groups(entries, selected: "6", showingOlder: true)
    #expect(shown.recent.map(\.id) == ["0", "1", "2", "3", "7"])
    #expect(shown.older.map(\.id) == ["4", "5", "6", "8"])
}

@Test func sidebarThreadActivityTiesHaveStableOrdering() {
    var store = RecordStore()
    for id in ["b", "a"] {
        store.rooms[id] = ["room_id": .string(id), "parent_room_id": .string("parent"), "description": .string("Summary")]
    }
    #expect(SidebarThread.entries(store: store, parent: "parent", unread: [:]).map(\.id) == ["a", "b"])
}

@MainActor @Test func serverGroupsThreadsByParentOncePerSnapshot() {
    let server = ServerModel(ServerProfile(address: "wss://chat.example/"))
    server.snapshot.store.rooms = [
        "general": ["room_id": .string("general")],
        "a": ["room_id": .string("a"), "parent_room_id": .string("general")],
        "b": ["room_id": .string("b"), "parent_room_id": .string("general")],
        "c": ["room_id": .string("c"), "parent_room_id": .string("other")]
    ]
    #expect(Set(server.threadIDs(of: "general")) == ["a", "b"])
    #expect(server.threadIDs(of: "other") == ["c"] && server.threadIDs(of: "a").isEmpty)
    // A new snapshot rebuilds the grouping.
    server.snapshot.store.rooms["d"] = ["room_id": .string("d"), "parent_room_id": .string("other")]
    #expect(Set(server.threadIDs(of: "other")) == ["c", "d"])
}

@MainActor @Test func unreadCountsCoverNestedThreadsAndLeaveOutUnlistedConversations() {
    let server = ServerModel(ServerProfile(address: "wss://chat.example/"))
    server.snapshot.store.joined = ["general", "nested", "orphan"]
    server.snapshot.store.rooms = [
        "general": ["room_id": .string("general")],
        "thread": ["room_id": .string("thread"), "parent_room_id": .string("general")],
        "nested": ["room_id": .string("nested"), "parent_room_id": .string("thread")],
        "elsewhere": ["room_id": .string("elsewhere")],
        "orphan": ["room_id": .string("orphan"), "parent_room_id": .string("elsewhere")]
    ]
    // A thread of a thread is listed under the room, so its messages have a row.
    #expect(Set(server.threadIDs(of: "general")) == ["thread", "nested"])
    #expect(SidebarThread.entries(store: server.snapshot.store, parent: "general", unread: ["nested": 2]).map(\.id).sorted() == ["nested", "thread"])
    // A thread of a room that is not joined has no row, and is not counted.
    server.unread = ["general": 1, "nested": 2, "orphan": 5, "gone": 7]
    #expect(server.listedUnread == 3)
}
