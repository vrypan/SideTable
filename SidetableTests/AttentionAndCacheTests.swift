import Foundation
import AppKit
import Testing
import ApronCore
@testable import Sidetable

@MainActor private func sampleServer(account: String = "ada") -> ServerModel {
    let server = ServerModel(ServerProfile(address: "wss://chat.example/", accountID: account))
    server.snapshot.phase = .ready
    server.snapshot.you = ["user_id": .string(account)]
    server.snapshot.store.joined = ["general"]
    server.snapshot.store.installRoom(["room_id": .string("general"), "title": .string("General")])
    server.snapshot.store.installMessage(sampleMessage("100"))
    return server
}
private func sampleMessage(_ id: String) -> JSONObject {
    ["message_id": .string(id), "log_id": .string(id), "room_id": .string("general"),
     "from": .object(["user_id": .string("other")]), "body": .object(["text": .string("Hello")])]
}

@MainActor @Test func attentionRegistrationsSurviveOtherWindowClosureAndStayAccountScoped() {
    let attention = ConversationAttention()
    let key = DraftKey(server: UUID(), account: "ada", room: "general")
    let first = UUID(), second = UUID()
    attention.update(first, key: key, readingLatest: true)
    attention.update(second, key: key, readingLatest: true)
    attention.remove(first)
    #expect(attention.contains(key))
    attention.update(second, key: key, readingLatest: false)
    #expect(!attention.contains(key))
    attention.update(second, key: key, readingLatest: true)
    #expect(!attention.contains(DraftKey(server: key.server, account: "ben", room: key.room)))
    #expect(!attention.contains(DraftKey(server: UUID(), account: key.account, room: key.room)))
    #expect(!attention.contains(DraftKey(server: key.server, account: key.account, room: "thread")))
    attention.remove(server: key.server)
    #expect(!attention.contains(key))
}

@MainActor @Test func onlyAttendedLatestConversationClearsUnreadAndAdvancesReadMarker() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = AppModel(storage: LocalStorage(directory: root))
    model.notificationsEnabled = false
    let server = sampleServer()
    model.servers = [server]; model.selectedServer = server.id
    let key = DraftKey(server: server.id, account: server.account, room: "general")
    server.unread["general"] = 3
    model.selectRoom("general", server: server)
    #expect(server.unread["general"] == 3) // Navigation alone is not reading.
    model.markRead("100", server: server, room: "general")
    #expect(model.readMarkers[key] == nil)
    let first = UUID(), second = UUID()
    model.updateAttention(first, server: server, room: "general", readingLatest: false)
    model.incoming(sampleMessage("101"), server: server)
    #expect(server.unread["general"] == 4)
    server.snapshot.store.installMessage(sampleMessage("101"))
    model.updateAttention(first, server: server, room: "general", readingLatest: true)
    #expect(server.unread["general"] == 0 && model.readMarkers[key] == "101")
    model.updateAttention(second, server: server, room: "general", readingLatest: true)
    model.attention.remove(first)
    model.incoming(sampleMessage("102"), server: server)
    #expect(server.unread["general"] == 0)
    model.updateAttention(second, server: server, room: "general", readingLatest: false)
    model.incoming(sampleMessage("103"), server: server)
    #expect(server.unread["general"] == 1)
    #expect(model.readMarkers[key] == "101")
    server.cached = true
    model.updateAttention(second, server: server, room: "general", readingLatest: true)
    #expect(server.unread["general"] == 1)
    #expect(!model.attention.contains(key))
    server.cached = false; server.snapshot.phase = .reconnecting
    model.updateAttention(second, server: server, room: "general", readingLatest: true)
    #expect(!model.attention.contains(key))
}

@MainActor @Test func cacheUsageAndDeletionOnlyTouchConversationFiles() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = LocalStorage(directory: root)
    let first = UUID(), second = UUID(), linked = UUID()
    try storage.write(["message": "one"], to: "cache-\(first).json")
    try storage.write(["message": "two"], to: "cache-\(second).json")
    try storage.write(["draft": "keep"], to: "drafts-v1.json")
    try storage.write(["unknown": "keep"], to: "cache-unrecognized.json")
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("cache-\(linked).json"), withDestinationURL: root.appendingPathComponent("drafts-v1.json"))
    let usage = try storage.conversationCacheUsage()
    #expect(Set(usage.keys) == [first, second])
    #expect(usage[first] == Int64(try Data(contentsOf: root.appendingPathComponent("cache-\(first).json")).count))
    try storage.removeConversationCache(first)
    try storage.removeConversationCache(first) // Clearing an absent cache is harmless.
    #expect(Set(try storage.conversationCacheUsage().keys) == [second])
    #expect(storage.read("drafts-v1.json", as: [String: String].self) == ["draft": "keep"])
    #expect(storage.read("cache-unrecognized.json", as: [String: String].self) != nil)
}

@MainActor @Test func departedRoomsDropUnreadCountsWhileLoadedThreadsKeepTheirs() {
    let server = sampleServer()
    server.snapshot.store.installRoom(["room_id": .string("thread"), "parent_room_id": .string("general")])
    server.snapshot.store.installRoom(["room_id": .string("departed")])
    server.snapshot.store.installRoom(["room_id": .string("departed-thread"), "parent_room_id": .string("departed")])
    server.snapshot.store.joined.insert("departed")
    server.unread = ["general": 1, "thread": 2, "departed": 3, "departed-thread": 4]
    server.liveMessageCounts = server.unread
    server.snapshot.store.applyListing(["left": .array([.object(["room_id": .string("departed")])])])
    server.reconcileConversationCounts()
    #expect(server.unread == ["general": 1, "thread": 2])
    #expect(server.liveMessageCounts == server.unread)
    // A reconnect's full listing can remove membership while retaining room metadata.
    server.snapshot.store.applyListing(["joined": .array([])], full: true)
    server.reconcileConversationCounts()
    #expect(server.unread["general"] == nil)
    #expect(server.unread["thread"] == 2)
    // Partial/offline snapshots must not erase counters before recovery finishes.
    server.snapshot.phase = .reconnecting
    server.snapshot.store = RecordStore()
    server.reconcileConversationCounts()
    #expect(server.unread["thread"] == 2)
}

@MainActor @Test func followingLiveMessagesRestoresTheLatestViewedMessage() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = LocalStorage(directory: root)
    let model = AppModel(storage: storage, connectOnLaunch: false)
    let server = sampleServer(), view = UUID()
    model.updateAttention(view, server: server, room: "general", readingLatest: true)
    for id in ["200", "300"] {
        server.snapshot.store.installMessage(sampleMessage(id))
        // This is the attention-state update driven by a changed latest message,
        // without any change to the native "bottom" scroll-position value.
        model.updateAttention(view, server: server, room: "general", readingLatest: true)
    }
    model.saveDrafts()
    let reopened = AppModel(storage: storage, connectOnLaunch: false)
    #expect(await reopened.restoreViewedMessage(server: server, room: "general") == "300")
    model.saveViewedMessage("100", server: server, room: "general")
    server.snapshot.store.installMessage(sampleMessage("400"))
    model.updateAttention(view, server: server, room: "general", readingLatest: false)
    #expect(await model.restoreViewedMessage(server: server, room: "general") == "100")
}

@MainActor @Test func clearingSavedConversationsPreservesLiveStateAndPreventsRecreation() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = LocalStorage(directory: root)
    let model = AppModel(storage: storage, cacheDelay: .milliseconds(20))
    let first = sampleServer(), second = sampleServer(account: "ben")
    model.servers = [first, second]
    let key = DraftKey(server: first.id, account: first.account, room: "general")
    model.drafts[key] = SavedDraft(text: "Keep my draft")
    model.readMarkers[key] = "100"; model.saveDrafts()
    await model.writeConversationCaches()
    #expect(model.cacheUsage.count == 2 && model.conversationCacheBytes > 0)
    model.scheduleCache()
    model.clearSavedConversations(server: first.id)
    try await Task.sleep(for: .milliseconds(60))
    await model.writeConversationCaches() // Later activity also cannot recreate cleared copies.
    #expect(Set(model.cacheUsage.keys) == [second.id])
    #expect(first.snapshot.store.messages["100"] != nil)
    #expect(first.profile.accountID == "ada" && first.snapshot.phase == .ready)
    #expect(model.readMarkers[key] == "100" && model.drafts[key]?.text == "Keep my draft")
    #expect(storage.read("drafts-v1.json", as: [DraftKey: SavedDraft].self)?[key]?.text == "Keep my draft")
    #expect(model.cacheError == nil)
    let orphan = UUID()
    try storage.write(["orphan": "cached"], to: "cache-\(orphan).json")
    second.cached = true
    model.clearSavedConversations()
    #expect(model.conversationCacheBytes == 0)
    #expect(second.snapshot.store.messages.isEmpty && !second.cached)
    #expect(first.snapshot.store.messages["100"] != nil)
    #expect(second.profile.accountID == "ben")
    await model.writeConversationCaches()
    #expect(try storage.conversationCacheUsage().isEmpty)
    // Suppression is intentionally limited to this launch.
    let nextLaunch = AppModel(storage: storage)
    nextLaunch.servers = [first]; await nextLaunch.writeConversationCaches()
    #expect(nextLaunch.conversationCacheBytes > 0)
}

private actor ConversationWriteGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var started = false
    func wait() async { started = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

@MainActor @Test func conversationCacheSkipsUnchangedServers() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = ConversationCacheWriter()
    let storage = LocalStorage(directory: root, cacheWriter: writer)
    let model = AppModel(storage: storage, connectOnLaunch: false)
    let first = sampleServer(), second = sampleServer(account: "ben")
    model.servers = [first, second]
    await model.writeConversationCaches()
    #expect(await writer.writeCount == 2)
    await model.writeConversationCaches()
    #expect(await writer.writeCount == 2)
    first.snapshot.store.messages["100"]?["body"] = .object(["text": .string("Updated")])
    await model.writeConversationCaches()
    #expect(await writer.writeCount == 3)
    let cached = try #require(storage.read("cache-\(first.id).json", as: CachedView.self))
    #expect(cached.messages.first?.object("body").string("text") == "Updated")
}

@MainActor @Test(arguments: [false, true]) func pendingCacheWriteCannotRestoreClearedOrPreviousAccountData(changeAccount: Bool) async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let gate = ConversationWriteGate()
    let writer = ConversationCacheWriter(beforeWrite: { await gate.wait() })
    let storage = LocalStorage(directory: root, cacheWriter: writer)
    let model = AppModel(storage: storage, connectOnLaunch: false)
    let server = sampleServer(); model.servers = [server]
    let write = Task { await model.writeConversationCaches() }
    for _ in 0..<200 {
        if await gate.started { break }
        try await Task.sleep(for: .milliseconds(2))
    }
    #expect(await gate.started)
    if changeAccount {
        server.profile.accountID = "ben"
        server.snapshot.you = ["user_id": .string("ben")]
    } else { model.clearSavedConversations(server: server.id) }
    await gate.release(); await write.value
    #expect(try storage.conversationCacheUsage().isEmpty)
    #expect(model.cacheError == nil)
}

@MainActor @Test func cacheInspectionFailureIsReportedWithoutChangingDrafts() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data("not a directory".utf8).write(to: root)
    let model = AppModel(storage: LocalStorage(directory: root))
    let server = sampleServer()
    model.servers = [server]
    let key = DraftKey(server: server.id, account: server.account, room: "general")
    model.drafts[key] = SavedDraft(text: "Keep this")
    model.clearSavedConversations()
    #expect(model.cacheError != nil)
    #expect(model.drafts[key]?.text == "Keep this")
    #expect(server.snapshot.store.messages["100"] != nil)
}

@Test func arrivalCountsPreserveReadingPositionAndIgnoreUnchangedTotals() {
    var arrivals = ConversationArrivals()
    let scroll1 = arrivals.receive(total: 20, followingLatest: false)
    #expect(!scroll1) // Opening has no backlog badge.
    #expect(arrivals.unread == 0)
    let scroll2 = arrivals.receive(total: 23, followingLatest: false)
    #expect(!scroll2) // Coalesced arrivals.
    #expect(arrivals.label == "3 new messages")
    let scroll3 = arrivals.receive(total: 23, followingLatest: false)
    #expect(!scroll3) // History/edit/reaction.
    #expect(arrivals.unread == 3)
    arrivals.reachedLatest()
    #expect(arrivals.label == "Latest")
    let scroll4 = arrivals.receive(total: 24, followingLatest: true)
    #expect(scroll4)
    #expect(arrivals.unread == 0)
    let scroll5 = arrivals.receive(total: 25, followingLatest: false)
    #expect(!scroll5)
    #expect(arrivals.label == "1 new message")
    let scroll6 = arrivals.receive(total: 0, followingLatest: false)
    #expect(!scroll6) // Account reset.
    #expect(arrivals.unread == 0)
}

@Test func arrivalCountsAreIndependentForEachConversationPane() {
    var reading = ConversationArrivals(), following = ConversationArrivals()
    _ = reading.receive(total: 0, followingLatest: false)
    _ = following.receive(total: 0, followingLatest: true)
    let scroll7 = reading.receive(total: 2, followingLatest: false)
    #expect(!scroll7)
    let scroll8 = following.receive(total: 2, followingLatest: true)
    #expect(scroll8)
    following.reachedLatest()
    #expect(reading.unread == 2)
    #expect(following.unread == 0)
}

@MainActor @Test func acceptedSendRequestsScrollingButEmptyAndBlockedSendsDoNot() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = AppModel(storage: LocalStorage(directory: root))
    let server = sampleServer()
    #expect(!model.send(server: server, room: "general"))
    model.setDraft(SavedDraft(text: "   \n"), server: server, room: "general")
    #expect(!model.send(server: server, room: "general"))
    model.setDraft(SavedDraft(text: "Hello"), server: server, room: "general")
    server.snapshot.phase = .disconnected
    #expect(!model.send(server: server, room: "general"))
    #expect(server.pending.isEmpty)
    server.snapshot.phase = .ready
    #expect(model.send(server: server, room: "general"))
    #expect(server.pending.count == 1)
    #expect(model.draft(server, room: "general").text.isEmpty)
    model.incoming(sampleMessage("101"), server: server)
    #expect(server.liveMessageCounts["general"] == 1)
    #expect(server.liveMessageCounts["thread"] == nil)
}

@MainActor @Test func dockBadgeTracksAllServersAndClearsWithoutAWindow() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = AppModel(storage: LocalStorage(directory: root), connectOnLaunch: false)
    model.notificationsEnabled = false
    var badge: String?
    var authorizationRequests = 0
    let controller = DockBadgeController(model: model, setBadge: { badge = $0 }, authorizeBadge: {
        authorizationRequests += 1
        return true
    })
    #expect(badge == nil)
    let first = sampleServer(), second = sampleServer(account: "ben")
    first.snapshot.store.installRoom(["room_id": .string("thread"), "parent_room_id": .string("general")])
    // Only conversations the sidebar lists count: not a room that is not joined.
    first.unread = ["general": 2, "thread": 3, "not-joined": 6]
    second.unread = ["general": 4]
    model.servers = [first, second]
    // Let the observer's MainActor task run after each mutation.
    try await Task.sleep(for: .milliseconds(20))
    #expect(badge == "9")
    #expect(authorizationRequests == 1)
    model.updateAttention(UUID(), server: first, room: "general", readingLatest: true)
    try await Task.sleep(for: .milliseconds(20))
    #expect(badge == "7")
    model.incoming(sampleMessage("101"), server: second)
    try await Task.sleep(for: .milliseconds(20))
    #expect(badge == "8")
    model.servers.removeAll { $0.id == first.id }
    try await Task.sleep(for: .milliseconds(20))
    #expect(badge == "5")
    second.unread = [:]
    try await Task.sleep(for: .milliseconds(20))
    #expect(badge == nil)
    #expect(authorizationRequests == 1)
    withExtendedLifetime(controller) {}
}

@MainActor @Test func dockBadgeUsesLatestCountWhenPermissionFinishes() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = AppModel(storage: LocalStorage(directory: root), connectOnLaunch: false)
    let server = sampleServer()
    model.servers = [server]
    server.unread["general"] = 7
    var badge: String?
    var permission: CheckedContinuation<Bool, Never>?
    let controller = DockBadgeController(model: model, setBadge: { badge = $0 }, authorizeBadge: {
        await withCheckedContinuation { permission = $0 }
    })
    try await Task.sleep(for: .milliseconds(20))
    #expect(badge == "7")
    model.updateAttention(UUID(), server: server, room: "general", readingLatest: true)
    permission?.resume(returning: true)
    try await Task.sleep(for: .milliseconds(20))
    #expect(badge == nil)
    withExtendedLifetime(controller) {}
}

@MainActor private final class FlippedTranscriptDocument: NSView {
    override var isFlipped: Bool { true }
}

/// The unit fixtures supply a synchronous stand-in for SwiftUI's scroll action.
/// Production positioning is exercised separately with a real lazy stack.
@MainActor private func transcriptProbe(in scroll: NSScrollView) -> TranscriptScrollObserver.Probe {
    let probe = TranscriptScrollObserver.Probe(frame: .zero)
    probe.scrollToLatest = { [weak scroll] in
        guard let scroll, let document = scroll.documentView else { return }
        let clip = scroll.contentView
        var bounds = clip.bounds
        bounds.origin.y = document.isFlipped ? max(document.bounds.minY, document.bounds.maxY - bounds.height) : document.bounds.minY
        let target = clip.constrainBoundsRect(bounds).origin
        if abs(clip.bounds.origin.y - target.y) > 0.5 {
            clip.scroll(to: target)
            scroll.reflectScrolledClipView(clip)
        }
    }
    scroll.documentView?.addSubview(probe)
    return probe
}

@MainActor @Test func latestTracksDocumentGrowthUntilUserScrollsAway() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1000))
    scroll.documentView = document
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    var atEnd = false
    probe.changed = { atEnd = $0 }
    probe.update(UUID())
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
    #expect(atEnd)
    document.setFrameSize(NSSize(width: 400, height: 1300))
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 100))
    document.setFrameSize(NSSize(width: 400, height: 1500))
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.minY - 100) <= 1)
    #expect(!atEnd)
}


@Test func unreadDividerUsesReadCursorAndSkipsOwnMessagesAndTombstones() {
    var own = sampleMessage("110"); own["from"] = .object(["user_id": .string("ada")])
    var deleted = sampleMessage("120"); deleted["deleted"] = .bool(true)
    let messages = [sampleMessage("100"), own, deleted, sampleMessage("130"), sampleMessage("140")]
    let boundary = ConversationUnreadBoundary(readMarker: "100", messages: messages, unreadCount: 2)
    #expect(boundary.firstUnread(in: messages, account: "ada") == "130")
    // The captured boundary remains even after the live read marker advances.
    let reopened = ConversationUnreadBoundary(readMarker: "140", messages: messages, unreadCount: 0)
    #expect(reopened.firstUnread(in: messages, account: "ada") == nil)
    #expect(boundary.firstUnread(in: messages, account: "ada") == "130")
}

@Test func unreadDividerDoesNotTreatLoadedHistoryAsNewWithoutUnreadState() {
    let messages = [sampleMessage("100"), sampleMessage("200")]
    let boundary = ConversationUnreadBoundary(readMarker: nil, messages: messages, unreadCount: 0)
    #expect(boundary.firstUnread(in: messages, account: "ada") == nil)
    #expect(boundary.firstUnread(in: messages + [sampleMessage("300")], account: "ada") == "300")
    let unread = ConversationUnreadBoundary(readMarker: nil, messages: messages, unreadCount: 2)
    #expect(unread.firstUnread(in: messages, account: "ada") == "100")
}

@Test func unreadDividerUsesNumericOrderAndFollowsEarlierUnreadHistoryPages() {
    let boundary = ConversationUnreadBoundary(readMarker: "9", messages: [sampleMessage("20")], unreadCount: 1)
    #expect(boundary.firstUnread(in: [sampleMessage("20")], account: "ada") == "20")
    #expect(boundary.firstUnread(in: [sampleMessage("8"), sampleMessage("10"), sampleMessage("20")], account: "ada") == "10")
}

@Test func unreadDividerClearsAtLatestAndTracksSubsequentUnreadMessages() {
    let messages = [sampleMessage("100"), sampleMessage("200")]
    var boundary = ConversationUnreadBoundary(readMarker: "100", messages: messages, unreadCount: 1)
    #expect(boundary.firstUnread(in: messages, account: "ada") == "200")
    boundary.reachedLatest("200")
    #expect(boundary.firstUnread(in: messages, account: "ada") == nil)
    boundary.reachedLatest("100")
    boundary.reachedLatest(nil)
    #expect(boundary.firstUnread(in: messages, account: "ada") == nil)
    let arrivals = messages + [sampleMessage("300")]
    #expect(boundary.firstUnread(in: arrivals, account: "ada") == "300")
    boundary.reachedLatest("300")
    #expect(boundary.firstUnread(in: arrivals, account: "ada") == nil)
}

@MainActor private final class CountingTranscriptClip: NSClipView {
    var scrollWrites = 0
    override func scroll(to newOrigin: NSPoint) {
        scrollWrites += 1
        super.scroll(to: newOrigin)
    }
}

@MainActor @Test func latestDoesNotRewriteAnUnchangedScrollPosition() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let clip = CountingTranscriptClip(frame: scroll.bounds)
    scroll.contentView = clip
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1000))
    scroll.documentView = document
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    let request = UUID()
    probe.update(request)
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
    clip.scrollWrites = 0
    for _ in 0..<5 {
        probe.update(request)
        NotificationCenter.default.post(name: NSView.boundsDidChangeNotification, object: clip)
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(clip.scrollWrites == 0)
    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
    for y in [700.25, 640.5, 520.75] {
        clip.scroll(to: NSPoint(x: 0, y: y))
        let writes = clip.scrollWrites
        probe.update(request)
        try await Task.sleep(for: .milliseconds(10))
        #expect(abs(clip.bounds.origin.y - y) < 0.01)
        #expect(clip.scrollWrites == writes)
    }
}

@MainActor @Test func readingPositionObservationDoesNotMoveTheTranscript() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1000))
    scroll.documentView = document
    for index in 0..<5 {
        let anchor = TranscriptMessageAnchor.Anchor(frame: NSRect(x: 0, y: index * 200, width: 400, height: 200))
        anchor.messageID = String(index)
        document.addSubview(anchor)
    }
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    var position: String?
    probe.positionChanged = { position = $0 }
    probe.update(nil)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 250))
    try await Task.sleep(for: .milliseconds(220))
    #expect(position == "1")
    #expect(scroll.contentView.bounds.origin.y == 250)
    probe.update(UUID())
    try await Task.sleep(for: .milliseconds(220))
    #expect(position == "bottom")
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
    // Simulate the SwiftUI redraw triggered by saving the observed position.
    probe.update(nil)
    try await Task.sleep(for: .milliseconds(220))
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
}

@MainActor @Test func unattendedTranscriptHoldsTheReadingPositionAcrossArrivals() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1000))
    scroll.documentView = document
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    var atEnd = false
    probe.changed = { atEnd = $0 }
    let request = UUID()
    probe.update(request)
    try await Task.sleep(for: .milliseconds(30))
    #expect(atEnd)
    // The window loses attention; arrivals grow the document below the viewport.
    probe.update(request, holdsPosition: true)
    document.setFrameSize(NSSize(width: 400, height: 1300))
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.minY - 800) <= 1)
    #expect(!atEnd)
    // Regaining attention leaves the unseen messages below for the reader.
    probe.update(request)
    document.setFrameSize(NSSize(width: 400, height: 1400))
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.minY - 800) <= 1)
}

@MainActor @Test func settlingLayoutKeepsAnEndPositionAtTheEnd() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1000))
    scroll.documentView = document
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    probe.update(nil)
    // The user scrolls to the end; lazy rows then shrink the document (AppKit
    // clamps the offset) and regrow it as the scroll settles.
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 800))
    document.setFrameSize(NSSize(width: 400, height: 760))
    scroll.contentView.scroll(to: scroll.contentView.constrainBoundsRect(scroll.contentView.bounds).origin)
    document.setFrameSize(NSSize(width: 400, height: 1150))
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
    // Away from the end, layout changes leave the reading position alone.
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 300))
    document.setFrameSize(NSSize(width: 400, height: 1300))
    try await Task.sleep(for: .milliseconds(30))
    #expect(scroll.contentView.bounds.origin.y == 300)
}

@MainActor @Test func onlyUserScrollingReportsNavigation() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1000))
    scroll.documentView = document
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    var scrolled = 0
    probe.userScrolled = { scrolled += 1 }
    probe.update(UUID()) // A programmatic jump to Latest is not user navigation.
    try await Task.sleep(for: .milliseconds(30))
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 100))
    #expect(scrolled == 0)
    NotificationCenter.default.post(name: NSScrollView.willStartLiveScrollNotification, object: scroll)
    #expect(scrolled == 1)
}

@MainActor @Test func attachmentRenderCacheIsScopedAndClearable() throws {
    let cache = AttachmentRenderCache()
    let url = URL(string: "https://media.example/cat.png")!
    let server = UUID()
    let key = AttachmentRenderCache.key(url, server: server, account: "ada")
    let bitmap = try #require(MediaCache.downsample(samplePhoto(width: 40, height: 30)))
    cache.store(image: NSImage(cgImage: bitmap, size: NSSize(width: 40, height: 30)), key)
    cache.store(metadata: ["title": .string("Cat")], key)
    #expect(cache.image(key)?.size == NSSize(width: 40, height: 30))
    #expect(cache.metadata(key)?.string("title") == "Cat")
    #expect(cache.image(AttachmentRenderCache.key(url, server: server, account: "ben")) == nil)
    #expect(cache.image(AttachmentRenderCache.key(url, server: UUID(), account: "ada")) == nil)
    cache.clear()
    #expect(cache.image(key) == nil && cache.metadata(key) == nil)
}

private actor HistoryTransport: ChatTransport {
    var frames = [WireFrame(method: "server", params: ["apron": .number(9), "auth": .array([.string("guest")]), "capabilities": .array([.string("rooms"), .string("history")])])]
    var receiver: CheckedContinuation<WireFrame, any Error>?
    func send(_ frame: WireFrame) async throws {
        guard let id = frame.id else { return }
        let result: JSONObject
        switch frame.method {
        case "auth": result = ["you": .object(["user_id": .string("ada")])]
        case "room_list": result = ["joined": .array([.object(["room_id": .string("general"), "log_id": .string("1")])])]
        case "history": result = ["latest_log_id": .string("102"), "history_log_id": .string("1"), "more": .bool(false),
                                  "first_log_id": .string("100"), "last_log_id": .string("102"),
                                  "messages": .array(["100", "101", "102"].map { .object(sampleMessage($0)) })]
        default: result = [:]
        }
        let response = WireFrame(id: id, result: result)
        if let receiver { self.receiver = nil; receiver.resume(returning: response) } else { frames.append(response) }
    }
    func receive() async throws -> WireFrame {
        if !frames.isEmpty { return frames.removeFirst() }
        return try await withCheckedThrowingContinuation { receiver = $0 }
    }
    func close() async { receiver?.resume(throwing: ClientError.disconnected); receiver = nil }
}

@MainActor @Test func savedHistorySeedsTheNextLaunchAndClearsWithSavedConversations() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = LocalStorage(directory: root)
    let profile = ServerProfile(address: "wss://chat.example/", accountID: "ada")
    try storage.write([profile], to: "servers-v1.json")
    let session = ApronSession(transportFactory: { HistoryTransport() })
    await session.start()
    for _ in 0..<200 where await session.snapshot().phase != .signIn { try await Task.sleep(for: .milliseconds(5)) }
    try await session.authenticate(scheme: "guest", fields: [:])
    let model = AppModel(storage: storage, connectOnLaunch: false)
    let server = model.servers[0]
    server.session = session; server.snapshot = await session.snapshot()
    await model.writeConversationCaches()
    await session.stop()
    let saved = try #require(storage.read("cache-\(profile.id).json", as: CachedView.self))
    #expect(saved.messages.isEmpty)
    #expect(saved.history?.streams["general"]?.checkpoint == 102)
    #expect(saved.history?.messages.count == 3)
    let relaunch = AppModel(storage: storage, connectOnLaunch: false)
    let restored = relaunch.servers[0]
    #expect(restored.cached && restored.snapshot.store.timeline("general").count == 3)
    #expect(restored.historySeed?.account == "ada")
    relaunch.clearSavedConversations(server: restored.id)
    #expect(restored.historySeed == nil)
}

@MainActor @Test func observerCorrectsAViewThatAssumedItLeftTheEnd() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    scroll.documentView = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    var reports: [Bool] = []
    probe.changed = { reports.append($0) }
    probe.update(nil)
    try await Task.sleep(for: .milliseconds(30))
    #expect(reports == [true])
    // Restoring a saved message in a short conversation sets the view to "not at
    // the end" without moving anything; the observer must report the end again.
    probe.update(nil, believedAtEnd: false)
    try await Task.sleep(for: .milliseconds(30))
    #expect(reports == [true, true])
    probe.update(nil, believedAtEnd: true)
    try await Task.sleep(for: .milliseconds(30))
    #expect(reports == [true, true])
}

@MainActor @Test func sendingWithReturnKeepsLatestPinnedThroughComposerAndMessageLayout() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 1000))
    scroll.documentView = document
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    var userScrolls = 0
    probe.userScrolled = { userScrolls += 1 }
    probe.currentEvent = {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                        windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                        isARepeat: false, keyCode: 36)
    }
    probe.update(UUID())
    try await Task.sleep(for: .milliseconds(30))
    // Clearing a multiline composer resizes the viewport. SwiftUI then adjusts
    // the offset before the acknowledged message finishes its layout.
    scroll.setFrameSize(NSSize(width: 400, height: 300))
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 650))
    document.setFrameSize(NSSize(width: 400, height: 1400))
    try await Task.sleep(for: .milliseconds(30))
    #expect(userScrolls == 0)
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
    document.setFrameSize(NSSize(width: 400, height: 1550))
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
}

@MainActor @Test func membersPanelStateIsRestoredOnLaunch() {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = LocalStorage(directory: root)
    let model = AppModel(storage: storage, connectOnLaunch: false)
    #expect(!model.showMembers)
    model.showMembers = true
    #expect(AppModel(storage: storage, connectOnLaunch: false).showMembers)
    model.showMembers = false
    #expect(!AppModel(storage: storage, connectOnLaunch: false).showMembers)
    #expect(model.membersWidth == AppModel.defaultMembersWidth)
    model.membersWidth = 320
    model.saveMembersPanel()
    #expect(AppModel(storage: storage, connectOnLaunch: false).membersWidth == 320)
    // Launching must not overwrite the saved width before restoring it.
    #expect(storage.read("members-panel-v1.json", as: SavedMembersPanel.self)?.width == 320)
    model.showMembers = true
    _ = AppModel(storage: storage, connectOnLaunch: false)
    #expect(AppModel(storage: storage, connectOnLaunch: false).membersWidth == 320)
    // A width outside the panel's limits, such as one edited by hand, is clamped.
    try? storage.write(SavedMembersPanel(expanded: true, width: 5000), to: "members-panel-v1.json")
    #expect(AppModel(storage: storage, connectOnLaunch: false).membersWidth == AppModel.membersWidthRange.upperBound)
}

@MainActor @Test func membersPanelFilesWithoutWidthUseTheDefault() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = LocalStorage(directory: root)
    try storage.write(["expanded": true], to: "members-panel-v1.json")
    let model = AppModel(storage: storage, connectOnLaunch: false)
    #expect(model.showMembers && model.membersWidth == AppModel.defaultMembersWidth)
}

/// Live activity produces a snapshot per event; saved history is rewritten promptly
/// for the first change, then at most once per interval.
@MainActor @Test func continuousActivitySpacesConversationCacheWrites() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let writer = ConversationCacheWriter()
    let model = AppModel(storage: LocalStorage(directory: root, cacheWriter: writer), cacheDelay: .milliseconds(10),
                         cacheInterval: .milliseconds(400), connectOnLaunch: false)
    let server = sampleServer(); model.servers = [server]
    let start = ContinuousClock.now
    var index = 200
    while start.duration(to: .now) < .milliseconds(1000) {
        server.snapshot.store.installMessage(sampleMessage(String(index))); index += 1
        model.scheduleCache()
        try await Task.sleep(for: .milliseconds(10))
    }
    // Writes near 10 ms, 410 ms and 810 ms, rather than one per batch of events.
    let writes = await writer.writeCount
    #expect((2...3).contains(writes))
    try await Task.sleep(for: .milliseconds(450))
    let cached = try #require(model.storage.read("cache-\(server.id).json", as: CachedView.self))
    #expect(cached.messages.last?.string("message_id") == String(index - 1))
}

@MainActor @Test func shrinkingTranscriptClampsAnEndPositionWithoutUserScrolling() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
    scroll.documentView = document
    let probe = transcriptProbe(in: scroll)
    defer { probe.stop() }
    probe.update(nil)
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 1800))
    // Lazy layout replaces its estimated height. No user scroll or explicit
    // AppKit clamp should be needed to bring the viewport back into the document.
    document.setFrameSize(NSSize(width: 400, height: 500))
    // Simulate a stale lazy-stack offset applied after AppKit clamps the resize,
    // before the final layout notification.
    scroll.contentView.scroll(to: NSPoint(x: 0, y: 1800))
    NotificationCenter.default.post(name: NSView.frameDidChangeNotification, object: document)
    try await Task.sleep(for: .milliseconds(30))
    #expect(abs(scroll.documentVisibleRect.maxY - document.bounds.maxY) <= 1)
    #expect(scroll.documentVisibleRect.intersects(document.bounds))
}

@MainActor @Test func latestDelegatesToSwiftUIWithoutMovingTheNativeClip() async throws {
    let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
    let document = FlippedTranscriptDocument(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
    scroll.documentView = document
    let probe = TranscriptScrollObserver.Probe(frame: .zero)
    var requests = 0
    probe.scrollToLatest = { requests += 1 }
    document.addSubview(probe)
    defer { probe.stop() }
    let request = UUID()
    probe.update(request)
    try await Task.sleep(for: .milliseconds(30))
    #expect(requests == 1)
    #expect(scroll.contentView.bounds.origin.y == 0)
    probe.update(request)
    try await Task.sleep(for: .milliseconds(30))
    #expect(requests == 1)
    document.setFrameSize(NSSize(width: 400, height: 2500))
    try await Task.sleep(for: .milliseconds(30))
    #expect(requests == 2)
    #expect(scroll.contentView.bounds.origin.y == 0)
}

@MainActor @Test func readCursorsFromOtherDevicesAdvanceMarkersAndUnread() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = AppModel(storage: LocalStorage(directory: root))
    model.notificationsEnabled = false
    let server = sampleServer()
    model.servers = [server]; model.selectedServer = server.id
    let key = DraftKey(server: server.id, account: server.account, room: "general")
    model.readMarkers[key] = "100"
    server.unread["general"] = 5
    model.readElsewhere(room: "general", message: "103", unread: 2, server: server)
    #expect(model.readMarkers[key] == "103" && server.unread["general"] == 2)
    // Cursors only move forward: an older or repeated cursor changes nothing.
    model.readElsewhere(room: "general", message: "101", unread: 4, server: server)
    model.readElsewhere(room: "general", message: "103", unread: 4, server: server)
    #expect(model.readMarkers[key] == "103" && server.unread["general"] == 2)
    // A conversation being read here keeps its zero count.
    model.updateAttention(UUID(), server: server, room: "general", readingLatest: true)
    model.readElsewhere(room: "general", message: "104", unread: 1, server: server)
    #expect(model.readMarkers[key] == "104" && server.unread["general"] == 0)
}
