import SwiftUI
import AppKit
import ApronCore
import UniformTypeIdentifiers

/// Resolve observed server state outside the expensive row hierarchy. Equality
/// excludes unrelated records, while local UI/stream/emoji state remains observed.
struct MessageRow: View {
    @Bindable var model: AppModel
    @Bindable var server: ServerModel
    let message: JSONObject
    var editMessage: ((JSONObject, [JSONObject]) -> Void)? = nil
    var focusComposer: () -> Void = {}

    var body: some View {
        MessageRowContent(model: model, server: server, message: message,
                          presentation: MessageRowPresentation(server: server, message: message),
                          editMessage: editMessage, focusComposer: focusComposer).equatable()
    }
}

/// A bounded message dependency set, not a retained copy of the entire history.
/// Shared user/room dictionaries also support references arriving in live text.
struct MessageRowPresentation: Equatable {
    let snapshot: SessionSnapshot
    let account: String
    let roomTitles: [String: String]

    @MainActor init(server: ServerModel, message: JSONObject) {
        let source = server.snapshot
        account = server.account
        var value = SessionSnapshot()
        value.phase = source.phase; value.server = source.server; value.you = source.you
        value.isGuest = source.isGuest
        value.store.users = source.store.users; value.store.aliases = source.store.aliases
        value.store.ownID = source.store.ownID
        value.store.rooms = source.store.rooms; value.store.members = source.store.members
        value.store.joined = source.store.joined
        let id = message.string("message_id") ?? ""
        let room = message.string("room_id") ?? ""
        if message.object("from").string("user_id") == account {
            value.readReceipts = source.readReceipts[room].map { [room: $0] } ?? [:]
        }
        let reactions = source.store.reactionSummary(id)
        for user in Set(reactions.values.flatMap { $0 }) {
            let key = RecordKey(id, user)
            value.store.reactions[key] = source.store.reactions[key]
        }
        value.store.reactionFirstSeen[id] = source.store.reactionFirstSeen[id]
        let text = message.object("body").string("text") ?? ""
        let embeds = message.object("body").objects("embeds")
        let discovered = ApronLinkDiscovery.shared.missingEmbeds(in: text,
            markdown: message.object("body").string("format") == "markdown", endpoint: server.profile.address, existing: embeds)
        var references = Set([id])
        if let reply = message.object("reply_to").string("message_id") { references.insert(reply) }
        for embed in embeds + discovered {
            guard embed.string("kind") != "upload", let address = embed.string("url"),
                  let url = ApronLinkPreview.destination(address, endpoint: server.profile.address),
                  let link = try? ApronLink(url.absoluteString), let target = link.message else { continue }
            references.insert(target)
        }
        value.store.messages = Dictionary(uniqueKeysWithValues: references.compactMap { id in
            source.store.messages[id].map { (id, $0) }
        })
        snapshot = value
        if embeds.contains(where: { $0.string("kind") == "append" }), source.supports("rooms") {
            roomTitles = Dictionary(uniqueKeysWithValues: source.store.rooms.keys.map { ($0, server.title($0)) })
        } else { roomTitles = server.roomReferenceNames(in: text) }
    }

    func roomReferenceNames(in text: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: RoomReferenceDisplay.ids(in: text).compactMap { id in roomTitles[id].map { (id, $0) } })
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.account == rhs.account && lhs.roomTitles == rhs.roomTitles &&
            lhs.snapshot.phase == rhs.snapshot.phase && lhs.snapshot.server == rhs.snapshot.server &&
            lhs.snapshot.you == rhs.snapshot.you && lhs.snapshot.readOnly == rhs.snapshot.readOnly &&
            lhs.snapshot.isGuest == rhs.snapshot.isGuest && lhs.snapshot.store == rhs.snapshot.store &&
            lhs.snapshot.readReceipts == rhs.snapshot.readReceipts
    }
}

private struct MessageRowContent: View, @MainActor Equatable {
    @Bindable var model: AppModel
    @Bindable var server: ServerModel
    let message: JSONObject
    let presentation: MessageRowPresentation
    var editMessage: ((JSONObject, [JSONObject]) -> Void)? = nil
    var focusComposer: () -> Void = {}

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.model === rhs.model && lhs.server === rhs.server && lhs.message == rhs.message &&
            lhs.presentation == rhs.presentation && (lhs.editMessage == nil) == (rhs.editMessage == nil)
    }
    @State private var appendReader = LiveTextReader()
    @State private var streamRetry = 0
    @State private var startingThread = false
    @State private var selectedUserProfile: String?
    @State private var showingProfile = false
    @State private var showingSource = false
    @State private var deleting = false
    @State private var togglingTask = false
    @State private var showingReactionPicker = false
    @State private var menuHighlight = MessageMenuHighlight()
    @State private var isHovered = false
    @State private var showHoverActions = false
    private var id: String { message.string("message_id") ?? "" }
    private var sender: JSONObject { message.object("from") }
    private var text: String { message.object("body").string("text") ?? "" }
    private var appendEmbed: JSONObject? {
        guard !message.bool("deleted") else { return nil }
        return message.object("body").objects("embeds").first { $0.string("kind") == "append" }
    }
    private var displayedText: String { text + (appendEmbed.map { appendReader.text(for: $0, scope: presentation.account) } ?? "") }
    private var streamKey: LiveTextTaskKey {
        LiveTextTaskKey(embed: appendEmbed ?? [:], account: presentation.account, active: presentation.snapshot.phase == .ready && !server.cached, retry: streamRetry)
    }
    private var displayEmbeds: [JSONObject] {
        let existing = message.object("body").objects("embeds")
        return existing.filter { $0.string("kind") != "append" } + localPreviews
    }
    private var localPreviews: [JSONObject] {
        let hidden = model.linkPreviews.hidden(server: server.id, account: presentation.account, message: id)
        let existing = message.object("body").objects("embeds")
        let markdown = message.object("body").string("format") == "markdown"
        let github = GitHubPreviewCache.shared.missingEmbeds(in: text, existing: existing, markdown: markdown)
        let apron = ApronLinkDiscovery.shared.missingEmbeds(in: text, markdown: markdown,
                                                          endpoint: server.profile.address, existing: existing)
        return (github + apron).filter { !hidden.contains($0.string("url") ?? "") }
    }
    private var profile: UserProfile { UserProfile(recorded: sender, store: presentation.snapshot.store) }
    private var mentionNames: [String: String] {
        let store = presentation.snapshot.store
        return Dictionary(uniqueKeysWithValues: MessageMentions.userIDs(in: displayedText).compactMap { id in
            guard store.users[id] != nil || store.aliases[id] != nil else { return nil }
            return (id, store.displayName(["user_id": .string(id)]))
        })
    }
    private var canWrite: Bool { presentation.snapshot.phase == .ready && !server.cached && !presentation.snapshot.readOnly && !message.bool("deleted") }
    private var canStartThread: Bool {
        canWrite && presentation.snapshot.supports("rooms") && message.string("room_id").flatMap { presentation.snapshot.store.rooms[$0] }.map { $0.string("parent_room_id") == nil } == true
    }
    private var link: URL? { MessageLink.url(endpoint: server.profile.address, message: message, rooms: presentation.snapshot.store.rooms) }
    var body: some View {
        let _ = RenderProfile.count("rowBody")
        // A server announcement or room notice says who it was sent to, in place
        // of a sender, and stands on a tinted card.
        let scope = SystemScope(message: message)
        HStack(alignment: .top, spacing: 12) {
            if let scope { SystemScopeIcon(scope: scope) } else {
                UserProfileButton(model: model, server: server, recorded: sender, presentedName: profile.name, presentedAccount: presentation.account) {
                    AvatarView(name: profile.name, source: profile.avatar, endpoint: URL(string: server.profile.address), cache: server.avatars)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if let scope {
                        SystemScopeLabel(scope: scope, detail: scope.detail(
                            server: presentation.snapshot.server.string("title") ?? server.profile.address,
                            room: message.string("room_id").map { server.title($0) }, sender: sender.string("name")))
                    } else {
                        UserProfileButton(model: model, server: server, recorded: sender, presentedName: profile.name, presentedAccount: presentation.account) {
                            Text(userText: profile.name).font(.callout.weight(.semibold))
                        }
                    }
                    ForEach(scope == nil ? profile.roles : [], id: \.self) { role in
                        Text(userText: role).font(.caption2).padding(.horizontal, 4).overlay(RoundedRectangle(cornerRadius: 3).stroke(.quaternary))
                    }
                    if let time = message.logID("message_id") {
                        Text(Date(timeIntervalSince1970: Double(time) / 1000), style: .time).font(.caption2).foregroundStyle(.tertiary)
                    }
                    if !message.bool("deleted") {
                        HStack(spacing: 4) {
                            Button(action: reply) {
                                Image(systemName: "arrowshape.turn.up.left")
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .help("Reply to message")
                            .accessibilityLabel("Reply to message")
                            .accessibilityIdentifier("replyToMessage-" + id)
                            if presentation.snapshot.supports("reactions") {
                                Button { showingReactionPicker = true } label: {
                                    Image(systemName: "face.smiling")
                                        .frame(width: 20, height: 20)
                                        .contentShape(Rectangle())
                                }
                                .help("React to message")
                                .accessibilityLabel("React to message")
                                .accessibilityIdentifier("reactToMessage-" + id)
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .disabled(!canWrite)
                        .opacity(showHoverActions || showingReactionPicker ? 1 : 0)
                        .allowsHitTesting(showHoverActions || showingReactionPicker)
                        .accessibilityHidden(!showHoverActions && !showingReactionPicker)
                    }
                    if presentation.snapshot.supports("ext:editors"), let editor = MessageEdit.editorID(message) {
                        Text(userText: "edited by " + presentation.snapshot.store.displayName(["user_id": .string(editor)]))
                            .font(.caption2).foregroundStyle(.secondary).help("@" + editor)
                    } else if message.string("log_id") != message.string("message_id") { Text("edited").font(.caption2).foregroundStyle(.tertiary) }
                }
                if let reply = message.object("reply_to").string("message_id") {
                    let original = presentation.snapshot.store.messages[reply]
                    Button { showOriginal(reply) } label: {
                        Label(Spoilers.preview(original) ?? "Earlier message", systemImage: "arrowshape.turn.up.left")
                            .lineLimit(1).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).font(.system(size: model.messageSize)).foregroundStyle(.secondary.opacity(0.8))
                    .help("Show original message")
                    .accessibilityIdentifier("replyContext-" + id)
                }
                if message.bool("deleted") { Text("Message deleted").italic().foregroundStyle(.tertiary) }
                else {
                    if message.object("body").string("format") == "markdown" {
                        markdownBody
                            .id(presentation.account + "/" + id)
                    } else { EmojiMessageText(text: MessageTextDisplay.attributed(displayedText, names: mentionNames, roomNames: presentation.roomReferenceNames(in: displayedText)), size: model.messageSize, store: server.emojis) }
                    if appendEmbed != nil {
                        HStack {
                            Text(appendReader.snapshot.status).font(.caption).foregroundStyle(.secondary)
                            if appendReader.snapshot.ended {
                                Button("Reconnect") { streamRetry += 1 }.font(.caption).disabled(presentation.snapshot.phase != .ready)
                            }
                        }
                    }
                    ForEach(displayEmbeds, id: \.self) { embed in
                        if embed.string("kind") == "terminal", let embedID = embed.string("embed_id") {
                            Button {
                                server.terminalWindows.open(server: server, messageID: id, embedID: embedID)
                            } label: {
                                HStack {
                                    Label("Open Terminal", systemImage: "terminal")
                                    if let title = embed.string("title") { Text(userText: title).foregroundStyle(.secondary) }
                                    Text(embed.string("output") != nil ? "Finished" : (embed.string("url") == nil ? "Waiting" : "Live"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            .help(embed.string("output") != nil ? "Open saved terminal output" : "Open streaming terminal output")
                            .accessibilityIdentifier("openTerminal-" + embedID)
                        } else if embed.string("kind") != "upload", let address = embed.string("url"),
                           let preview = ApronLinkPreview(address: address, endpoint: server.profile.address,
                                                         store: presentation.snapshot.store, serverTitle: (presentation.snapshot.server.string("title") ?? server.profile.address)) {
                            ApronLinkPreviewCard(preview: preview, serverTitle: (presentation.snapshot.server.string("title") ?? server.profile.address)) {
                                model.receiveLink(preview.url, from: server)
                            }
                        } else {
                            AttachmentView(embed: embed, endpoint: URL(string: server.profile.address)!, serverID: server.id, account: presentation.account, mediaOrigins: presentation.snapshot.mediaOrigins)
                        }
                    }
                    let readers = server.cached ? [] : presentation.snapshot.readers(of: message, account: presentation.account)
                    if !readers.isEmpty {
                        let names = readers.map { presentation.snapshot.store.displayName(["user_id": .string($0)]) }
                        Label {
                            Text(userText: "Read by " + names.prefix(3).joined(separator: ", ") + (names.count > 3 ? " and \(names.count - 3) others" : ""))
                        } icon: { Image(systemName: "checkmark.circle") }
                            .font(.caption2).foregroundStyle(.secondary)
                            .help(names.joined(separator: ", "))
                            .accessibilityIdentifier("readReceipt-" + id)
                    }
                    let reactions = presentation.snapshot.store.reactionSummary(id)
                    if !reactions.isEmpty {
                        HStack(spacing: 5) {
                            ForEach(presentation.snapshot.store.reactionOrder(id), id: \.self) { emoji in
                                Button {
                                    if canWrite && presentation.snapshot.supports("reactions") { model.react(emoji, message: message, server: server) }
                                } label: {
                                    HStack(spacing: 4) {
                                        CustomEmojiView(key: emoji, store: server.emojis, size: 16)
                                        Text(String(reactions[emoji]!.count)).font(.caption)
                                    }.padding(.horizontal, 7).padding(.vertical, 3)
                                        .background(reactions[emoji]!.contains(presentation.account) ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08), in: Capsule())
                                }.buttonStyle(.plain)
                                    .help(ReactionEntry.isEmoji(emoji) ? "Right-click to see accounts that reacted" : UserText.isolated(server.emojis.catalog[emoji]?.alt ?? emoji))
                                    .contextMenu {
                                        Text(userText: "\(emoji) · Accounts")
                                        ForEach(reactions[emoji] ?? [], id: \.self) { userID in
                                            let person = UserProfile(recorded: reactionIdentity(userID), store: presentation.snapshot.store)
                                            Button(person.name == userID ? "@\(userID)" : "\(person.name) (@\(userID))") {
                                                selectedUserProfile = userID
                                            }
                                        }
                                    }
                            }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.padding(.horizontal, 24).padding(.vertical, 12)
            .background { if let scope { SystemCardBackground(scope: scope).padding(.horizontal, 12).padding(.vertical, 3) } }
            .background(MessageMenuHighlightView(highlight: menuHighlight, actions: messageActions).accessibilityHidden(true))
            .contentShape(Rectangle())
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("messageRow-" + id)
            .task(id: streamKey) {
                if let embed = appendEmbed, let endpoint = URL(string: server.profile.address) {
                    await appendReader.run(embed: embed, endpoint: endpoint, active: streamKey.active, scope: presentation.account)
                }
            }
            .onHover { hovering in
                isHovered = hovering
                if !hovering { showHoverActions = false }
            }
            .task(id: isHovered) {
                guard isHovered else { return }
                do { try await Task.sleep(for: .milliseconds(200)) }
                catch { return }
                guard !Task.isCancelled else { return }
                showHoverActions = true
            }
            .environment(\.openURL, OpenURLAction { url in
                if let user = MentionDisplay.userID(url, names: mentionNames) {
                    selectedUserProfile = user
                    return .handled
                }
                return MessageNavigation.open(url, relativeTo: server.profile.address, review: { model.receiveLink($0, from: server) })
            })
            .environment(\.messageActions, messageActions)
            .environment(\.messageMenuVisibility, menuHighlight.setVisible)
            .sheet(isPresented: $startingThread) {
                NewRoomView(model: model, server: server, parent: message.string("room_id"), sourceMessage: message)
            }
            .sheet(isPresented: $showingProfile) { UserProfileView(model: model, server: server, recorded: sender) }
            .sheet(isPresented: $showingSource) { MessageSourceView(message: message) }
            .sheet(isPresented: Binding(get: { selectedUserProfile != nil }, set: { if !$0 { selectedUserProfile = nil } })) {
                if let selectedUserProfile { UserProfileView(model: model, server: server, recorded: reactionIdentity(selectedUserProfile)) }
            }
            .onChange(of: presentation.account) { showingProfile = false; selectedUserProfile = nil }
            .confirmationDialog("Delete this message?", isPresented: $deleting) {
                Button("Delete Message", role: .destructive) { model.saveMessage(message, deleted: true, server: server) }
            }
            .sheet(isPresented: $showingReactionPicker) {
                EmojiPicker(store: server.emojis, favoriteScope: server.id.uuidString + "/" + presentation.account) { emoji, _ in
                    if canWrite && presentation.snapshot.supports("reactions") { model.react(emoji, message: message, server: server) }
                }
            }

    }
    private var markdownBody: some View {
        MarkdownMessageView(source: displayedText, size: model.messageSize, mentionNames: mentionNames,
                            roomNames: presentation.roomReferenceNames(in: displayedText), endpoint: server.profile.address,
                            reviewLink: { model.receiveLink($0, from: server) }, showMention: { selectedUserProfile = $0 },
                            emojiStore: server.emojis, toggleTask: canToggleTask ? { task in toggleTask(task) } : nil)
    }
    private var canToggleTask: Bool {
        canWrite && !model.preview && !togglingTask && appendEmbed == nil && editMessage != nil &&
            presentation.snapshot.canEditText(message, account: presentation.account)
    }
    private func toggleTask(_ task: MarkdownTask) {
        guard canToggleTask, let updated = task.toggled(in: text) else { return }
        var edit = MessageEdit(message: message, localPreviews: localPreviews)
        edit.text = updated
        togglingTask = true
        Task { @MainActor in
            defer { togglingTask = false }
            do { try await model.applyMessageEdit(edit, params: [:], server: server) }
            catch { server.error = error.localizedDescription }
        }
    }
    private var messageActions: [MessageAction] {
        var actions = [
            MessageAction(title: "Copy Link", enabled: link != nil, perform: copyLink),
            MessageAction(title: "View Profile", perform: { showingProfile = true }),
            MessageAction(title: "Copy Text", perform: {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(displayedText, forType: .string)
            }),
            MessageAction(title: "View Source", perform: { showingSource = true })
        ]
        if !message.bool("deleted") {
            actions.append(MessageAction(title: "Reply", enabled: canWrite, perform: reply))
            actions.append(MessageAction(title: "Start Thread…", enabled: canStartThread, perform: { startingThread = true }))
            if presentation.snapshot.supports("reactions") {
                actions.append(MessageAction(title: "React…", enabled: canWrite, perform: { showingReactionPicker = true }))
            }
            if presentation.snapshot.supports("edit") {
                actions.append(MessageAction(title: "Edit…", enabled: canWrite && editMessage != nil && presentation.snapshot.canEditText(message, account: presentation.account), perform: { editMessage?(message, localPreviews) }))
                actions.append(MessageAction(title: "Move to…", enabled: canWrite && presentation.snapshot.canMove(message), children: {
                    server.rooms.map { room in
                        MessageAction(title: server.title(room.string("room_id") ?? ""), perform: {
                            model.saveMessage(message, destination: room.string("room_id"), server: server)
                        })
                    }
                }))
                actions.append(MessageAction(title: "Delete…", destructive: true, perform: { deleting = true }))
            }
        }
        return actions
    }

    private func reactionIdentity(_ userID: String) -> JSONObject {
        presentation.snapshot.store.reactions[RecordKey(id, userID)]?.object("from") ?? ["user_id": .string(userID)]
    }
    private func reply() {
        guard canWrite else { return }
        let room = message.string("room_id") ?? ""
        var draft = model.draft(server, room: room); draft.replyTo = id
        model.setDraft(draft, server: server, room: room)
        focusComposer()
    }
    /// Same-server message links scroll to and highlight the original, loading older history as needed.
    private func showOriginal(_ reply: String) {
        // A moved original lives in its recorded room; otherwise replies share the reply's room.
        let room = presentation.snapshot.store.messages[reply]?.string("room_id") ?? message.string("room_id") ?? ""
        let target: JSONObject = ["room_id": .string(room), "message_id": .string(reply)]
        guard let url = MessageLink.url(endpoint: server.profile.address, message: target, rooms: presentation.snapshot.store.rooms) else { return }
        model.receiveLink(url, from: server)
    }
    private func copyLink() {
        guard let link else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(link.absoluteString, forType: .string)
    }

}
