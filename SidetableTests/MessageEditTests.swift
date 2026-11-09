import Foundation
import AppKit
import SwiftUI
import Testing
import ApronCore
@testable import Sidetable

private func editableMessage(_ embeds: [JSONObject], text: String = "Hello @ada") -> JSONObject {
    ["message_id": .string("100"), "log_id": .string("101"), "room_id": .string("room"),
     "from": .object(["user_id": .string("self")]), "reply_to": .object(["message_id": .string("99")]),
     "ext": .object(["custom": .string("kept")]),
     "body": .object(["text": .string(text), "format": .string("markdown"), "mentions": .array([.string("ada")]),
                      "custom": .bool(true), "embeds": .array(embeds.map(JSONValue.object))])]
}

@Test func messageEditPreservesSnapshotsAndDistinguishesSameURLAttachments() throws {
    let first: JSONObject = ["kind": .string("upload"), "embed_id": .string("first"), "title": .string("first.txt"),
        "url": .string("https://chat.example/file"), "og": .object(["title": .string("first.txt"), "description": .string("kept")])]
    let second: JSONObject = ["kind": .string("upload"), "embed_id": .string("second"), "title": .string("second.txt"),
        "url": .string("https://chat.example/file"), "og": .object(["title": .string("Server title")])]
    let link: JSONObject = ["kind": .string("link"), "url": .string("https://example.com"), "og": .object(["title": .string("Example")])]
    let original = editableMessage([first, second, link])
    var draft = MessageEdit(message: original)
    draft.attachments[0].title = "renamed.txt"
    draft.remove(1)
    let params = try draft.parameters(knownUserIDs: [])
    #expect(params.object("reply_to") == original.object("reply_to"))
    #expect(params.object("ext") == original.object("ext"))
    #expect(params["from"] == nil && params["log_id"] == nil)
    let body = params.object("body")
    #expect(body.string("format") == "markdown" && body.bool("custom"))
    #expect(body.strings("mentions") == ["ada"])
    let embeds = body.objects("embeds")
    #expect(embeds.count == 2 && embeds[0].string("embed_id") == "first" && embeds[1] == link)
    #expect(embeds[0].object("og").string("title") == "renamed.txt")
    #expect(embeds[0].object("og").string("description") == "kept")
    #expect(original.object("body").objects("embeds")[0] == first)
    draft.restore(1); draft.attachments[1].title = "other.txt"
    #expect(try draft.parameters(knownUserIDs: []).object("body").objects("embeds")[1].object("og").string("title") == "Server title")
}

@Test func messageEditDoesNotRemovePendingUploadsOrSaveEmptyMessages() throws {
    let pending: JSONObject = ["kind": .string("upload"), "embed_id": .string("pending"), "title": .string("photo.png")]
    var draft = MessageEdit(message: editableMessage([pending], text: ""))
    #expect(!draft.attachments[0].canRemove && !draft.attachments[0].canRename)
    draft.remove(0)
    #expect(draft.keptAttachments.count == 1 && !draft.changed && draft.canSave)
    draft = MessageEdit(message: editableMessage([["kind": .string("link"), "url": .string("https://example.com")]], text: ""))
    draft.remove(0)
    #expect(!draft.canSave)
    #expect(throws: MessageEdit.EditError.self) { try draft.parameters(knownUserIDs: []) }
    draft.restore(0)
    #expect(draft.canSave && !draft.changed)
}

@Test func messageEditRecomputesMentionsOnlyWhenTextChanges() throws {
    var draft = MessageEdit(message: editableMessage([]))
    draft.text = "Now @ben and @ada plus @unknown"
    #expect(try draft.parameters(knownUserIDs: ["ben"]).object("body").strings("mentions") == ["ada", "ben"])
    draft.text = "No mentions"
    #expect(try draft.parameters(knownUserIDs: ["ben"]).object("body").strings("mentions").isEmpty)
    #expect(draft.original.object("body").strings("mentions") == ["ada"])
}

@Test func messageEditRejectsOtherAccountsAndChangedMessages() throws {
    let original = editableMessage([])
    try MessageEdit.validate(original: original, current: original, account: "self")
    #expect(throws: MessageEdit.EditError.self) { try MessageEdit.validate(original: original, current: original, account: "other") }
    var updated = original; updated["log_id"] = .string("102")
    #expect(throws: MessageEdit.EditError.self) { try MessageEdit.validate(original: original, current: updated, account: "self") }
}

@MainActor @Test func hiddenGeneratedPreviewsStayLocalAndSurviveRelaunch() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = LocalStorage(directory: root)
    let preferences = LinkPreviewPreferences(storage: storage)
    let link = try #require(GitHubPreview("https://github.com/apron-chat/apron-web/pull/114"))
    let original = editableMessage([], text: link.url.absoluteString)
    var edit = MessageEdit(message: original, localPreviews: [link.embed])
    edit.remove(0)
    #expect(edit.changed && !edit.remoteChanged)
    #expect(try edit.parameters(knownUserIDs: []).object("body").objects("embeds").isEmpty)
    let server = UUID()
    try preferences.hide(edit.hiddenPreviewURLs, server: server, account: "self", message: "100")
    let reopened = LinkPreviewPreferences(storage: storage)
    #expect(reopened.hidden(server: server, account: "self", message: "100") == [link.url.absoluteString])
    #expect(reopened.hidden(server: server, account: "other", message: "100").isEmpty)
    #expect(reopened.hidden(server: UUID(), account: "self", message: "100").isEmpty)
    try reopened.clear(server: server)
    #expect(reopened.hidden(server: server, account: "self", message: "100").isEmpty)
}

@Test func v10LiveEmbedsRetainIdentityAndRejectCompletedDrafts() throws {
    for kind in ["append", "terminal"] {
        let embed: JSONObject = ["kind": .string(kind), "embed_id": .string("live"), "url": .string("https://chat.example/live")]
        let original = editableMessage([embed])
        var draft = MessageEdit(message: original)
        draft.text = "Hello @&ops"
        let members: [JSONObject] = [["user_id": .string("ben"), "roles": .array([.string("ops")])]]
        let body = try draft.parameters(knownUserIDs: ["ben"], protocolVersion: 10, members: members).object("body")
        #expect(body.objects("embeds") == [embed])
        #expect(body.strings("mentions") == ["ben"])
        #expect(draft.attachments[0].removesContent)
        var completed = original
        completed["body"] = .object(["text": .string("Hello @ada finished")])
        #expect(throws: MessageEdit.EditError.self) { try MessageEdit.validate(original: original, current: completed, account: "self") }
        draft.remove(0)
        #expect(try draft.parameters(knownUserIDs: []).object("body").objects("embeds").isEmpty)
    }
}

@Test func sharedEditsSendOnlyTextAndRejectRevokedOrStaleGrants() throws {
    var message = editableMessage([["kind": .string("upload"), "embed_id": .string("file"), "title": .string("file.txt")]])
    message["ext"] = .object(["editors": .object(["body.text": .string("mentioned"), "edited_by": .string("ada")])])
    var draft = MessageEdit(message: message)
    draft.text = "Shared update @outsider"
    draft.shareWithMentions = false
    draft.attachments[0].title = "renamed.txt"
    let params = try draft.parameters(knownUserIDs: ["outsider"], textOnly: true, sharingSupported: true)
    #expect(params == ["message_id": .string("100"), "room_id": .string("room"), "body": .object(["text": .string("Shared update @outsider")])])
    try MessageEdit.validate(original: message, current: message, account: "ada", sharedEditing: true)
    #expect(throws: MessageEdit.EditError.self) { try MessageEdit.validate(original: message, current: message, account: "ada") }
    #expect(throws: MessageEdit.EditError.self) { try MessageEdit.validate(original: message, current: message, account: "outsider", sharedEditing: true) }
    var revoked = message; revoked["ext"] = .object([:])
    #expect(throws: MessageEdit.EditError.self) { try MessageEdit.validate(original: message, current: revoked, account: "ada", sharedEditing: true) }
    #expect(MessageEdit.editorID(message) == "ada")
    #expect(MessageEdit.editorID(revoked) == nil)
}

@Test func authorsCanGrantAndRevokeSharedEditingWithoutEchoingAttribution() throws {
    var draft = MessageEdit(message: editableMessage([]))
    draft.shareWithMentions = true
    #expect(draft.changed && draft.remoteChanged)
    #expect(throws: MessageEdit.EditError.self) { try draft.parameters(knownUserIDs: []) }
    let granted = try draft.parameters(knownUserIDs: [], sharingSupported: true)
    #expect(granted.object("ext").object("editors") == ["body.text": .string("mentioned")])
    #expect(granted.object("ext").string("custom") == "kept")
    var message = editableMessage([])
    message["ext"] = .object(["editors": .object(["body.text": .string("mentioned"), "edited_by": .string("ada"), "future": .string("kept")])])
    var revoke = MessageEdit(message: message); revoke.shareWithMentions = false
    let result = try revoke.parameters(knownUserIDs: [], sharingSupported: true)
    #expect(result.object("ext").object("editors") == ["future": .string("kept")])
    var authorSave = MessageEdit(message: message); authorSave.text = "Changed"
    #expect(try authorSave.parameters(knownUserIDs: [], sharingSupported: true).object("ext").object("editors")["edited_by"] == nil)
}

@MainActor @Test func composerIncludesEditingGrantOnlyForSupportedMessages() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let model = AppModel(storage: LocalStorage(directory: root), connectOnLaunch: false, credentials: MemoryCredentialStore())
    let server = ServerModel(ServerProfile(address: "wss://chat.example/", accountID: "self"))
    server.snapshot.phase = .ready
    server.snapshot.store.users["ada"] = ["user_id": .string("ada")]
    for supported in [true, false] {
        server.snapshot.server = ["capabilities": .array((supported ? ["edit", "ext:editors"] : ["edit"]).map(JSONValue.string))]
        model.setDraft(SavedDraft(text: "List @ada", shareWithMentions: true), server: server, room: "room")
        #expect(model.send(server: server, room: "room"))
        let params = try #require(server.pending.last).params
        #expect((params.object("ext").object("editors").string("body.text") == "mentioned") == supported)
        #expect(params.object("body").strings("mentions") == ["ada"])
        #expect(!model.draft(server, room: "room").shareWithMentions)
    }
    let old = try JSONDecoder().decode(SavedDraft.self, from: Data(#"{"text":"old draft"}"#.utf8))
    #expect(!old.shareWithMentions)
    let shared = SavedDraft(text: "shared", shareWithMentions: true)
    #expect(try JSONDecoder().decode(SavedDraft.self, from: JSONEncoder().encode(shared)) == shared)
}

@MainActor @Test func renderSharedEditingPreview() async throws {
    guard ProcessInfo.processInfo.environment["SIDETABLE_EDITING_PREVIEW"] == "1" else { return }
    let model = AppModel(preview: true)
    let server = try #require(model.servers.first)
    server.snapshot.server["capabilities"] = .array(["edit", "ext:editors", "activity"].map(JSONValue.string))
    let original: JSONObject = ["message_id": .string("1792348500000"), "log_id": .string("1792348600000"), "room_id": .string("general"),
        "from": .object(["user_id": .string("ada")]),
        "body": .object(["text": .string("Lunch orders, @ben @maya:\n- Ada: soup\n- Ben: salad"), "format": .string("markdown"), "mentions": .array([.string("ben"), .string("maya")])]),
        "ext": .object(["editors": .object(["body.text": .string("mentioned"), "edited_by": .string("ben")])])]
    server.snapshot.readReceipts = ["general": ["ben": 1792348500000, "maya": 1792348500000]]
    let root = VStack(alignment: .leading, spacing: 24) {
        MessageRow(model: model, server: server, message: original)
        Divider()
        MessageEditorView(message: original, account: "ada", sharingSupported: true, knownUserIDs: ["ben", "maya"], contextID: "preview", onClose: {}) { _, _ in }
    }.padding(20).frame(width: 650).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .dark)
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 650, height: 600), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false; window.appearance = NSAppearance(named: .darkAqua)
    let host = NSHostingView(rootView: root)
    window.contentView = host; window.makeKeyAndOrderFront(nil)
    defer { window.contentView = nil; window.close() }
    for _ in 0..<8 { host.layoutSubtreeIfNeeded(); try await Task.sleep(for: .milliseconds(20)) }
    let bitmap = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: bitmap)
    let png = try #require(bitmap.representation(using: .png, properties: [:]))
    print("EDITING_PREVIEW_DATA " + png.base64EncodedString())
}
