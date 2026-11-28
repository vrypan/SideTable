import SwiftUI
import AppKit
import ApronCore
import UniformTypeIdentifiers

struct TranscriptNotices {
    var leading: [Notice] = []
    var after: [String: [Notice]] = [:]
    /// Notices without a room, such as a server welcome: shown after the last
    /// message, where the reader is looking, until dismissed.
    var trailing: [Notice] = []
    var latest: UUID?

    init(_ notices: [Notice], room: String, messages: [JSONObject], dismissed: (Notice) -> Bool = { _ in false }) {
        let ids = messages.compactMap { message in message.logID("message_id").map { ($0, message.string("message_id")!) } }
        for notice in notices {
            guard let place = notice.record.string("room_id") else {
                if !dismissed(notice) { trailing.append(notice); latest = notice.id }
                continue
            }
            guard place == room else { continue }
            latest = notice.id
            // The last shown message at or before the notice's arrival.
            if let anchor = notice.after, let index = ids.lastIndex(where: { $0.0 <= anchor }) {
                after[ids[index].1, default: []].append(notice)
            } else { leading.append(notice) }
        }
    }
}

/// Who else received a message from a system identity (Appendix A.1). The
/// protocol gives such messages no severity, only this scope, so the scope
/// decides how they stand out from people's messages.
enum SystemScope: Equatable {
    /// `~server`: everyone on the server.
    case server
    /// `~room`: every member of the room.
    case room
    /// `~private`, or any notice that is not part of history: this connection only.
    case personal

    /// A logged message's scope; nil for a person's message.
    init?(message: JSONObject) {
        switch message.object("from").string("user_id") {
        case "~server": self = .server
        case "~room": self = .room
        case "~private": self = .personal
        default: return nil
        }
    }

    var symbol: String {
        switch self {
        case .server: "megaphone.fill"
        case .room: "number"
        case .personal: "eye.fill"
        }
    }
    var label: String {
        switch self {
        case .server: "Server announcement"
        case .room: "Room notice"
        case .personal: "Only you can see this"
        }
    }
    func detail(server: String, room: String?, sender: String? = nil) -> String {
        switch self {
        case .server: "Sent to everyone on " + server
        case .room: "Sent to everyone in " + (room ?? "this room")
        case .personal: "From " + (sender ?? "the server") + " · not saved"
        }
    }
    var tint: Color { Color(nsColor: nsTint) }
    /// Darker in light mode, where the label is text on a pale tint.
    private var nsTint: NSColor {
        let (dark, light): (Int, Int) = switch self {
        case .server: (0xFF9F0A, 0xB85C00)
        case .room: (0xBF5AF2, 0x8944AB)
        case .personal: (0x0A84FF, 0x0066CC)
        }
        return NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
                           blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
    }
}

/// The scope's filled icon, in the place a sender's avatar takes.
struct SystemScopeIcon: View {
    let scope: SystemScope
    var body: some View {
        Image(systemName: scope.symbol).font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
            .frame(width: 26, height: 26).background(scope.tint, in: Circle())
            .frame(width: 34, alignment: .center).accessibilityHidden(true)
    }
}

/// The scope in words, with whom the message was sent to.
struct SystemScopeLabel: View {
    let scope: SystemScope
    let detail: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(scope.label.uppercased()).font(.caption.weight(.bold)).kerning(0.4).foregroundStyle(scope.tint)
                .lineLimit(1).layoutPriority(1)
            Text(userText: detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

/// A tinted card with a solid bar on its leading edge.
struct SystemCardBackground: View {
    let scope: SystemScope
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        shape.fill(scope.tint.opacity(0.13))
            .overlay(alignment: .leading) { Rectangle().fill(scope.tint).frame(width: 4) }
            .clipShape(shape)
            .overlay(shape.strokeBorder(scope.tint.opacity(0.38)))
    }
}

/// Server notices such as `~private` command replies. They are visible only on this
/// connection and are never part of history.
struct NoticeView: View {
    @Bindable var model: AppModel
    @Bindable var server: ServerModel
    let notice: Notice
    var dismiss: (() -> Void)? = nil
    var body: some View {
        let body = notice.record.object("body")
        let scope = SystemScope.personal
        let name = notice.record.object("from").string("name").flatMap { $0.isEmpty || $0 == server.displayTitle ? nil : $0 }
        HStack(alignment: .top, spacing: 12) {
            SystemScopeIcon(scope: scope)
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    SystemScopeLabel(scope: scope, detail: scope.detail(server: server.displayTitle, room: nil, sender: name ?? server.displayTitle))
                    Spacer(minLength: 0)
                    if let dismiss {
                        Button(action: dismiss) { Image(systemName: "xmark") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .help("Dismiss notice").accessibilityLabel("Dismiss notice")
                    }
                }
                if body.string("format") == "markdown", let text = body.string("text") {
                    MarkdownMessageView(source: text, size: model.messageSize, roomNames: server.roomReferenceNames(in: text), endpoint: server.profile.address,
                                        reviewLink: { model.receiveLink($0, from: server) }, emojiStore: server.emojis)
                } else {
                    EmojiMessageText(text: MessageTextDisplay.attributed(body.string("text") ?? "Server notice", roomNames: server.roomReferenceNames(in: body.string("text") ?? "")), size: model.messageSize, store: server.emojis)
                }
            }
        }
        .padding(.leading, 12).padding(.trailing, 12).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading)
        .background(SystemCardBackground(scope: scope))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("notice")
        .environment(\.openURL, OpenURLAction { url in
            MessageNavigation.open(url, relativeTo: server.profile.address, review: { model.receiveLink($0, from: server) })
        })
    }
}

/// Notices without a room, such as a server welcome, while no conversation is
/// open to show them in; an open conversation shows them after its last message. Dismissing one also hides the identical
/// notice a server sends again on reconnect, for the rest of the app session; a
/// dismissed welcome stays hidden across launches.
struct ServerNoticesView: View {
    @Bindable var model: AppModel
    @Bindable var server: ServerModel
    var body: some View {
        let notices = server.snapshot.store.notices.filter {
            $0.record.string("room_id") == nil && !server.isDismissed($0)
        }
        if !notices.isEmpty {
            // Bounded, so accumulated notices cannot push the conversations off screen.
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(notices) { notice in
                        NoticeView(model: model, server: server, notice: notice) {
                            server.dismiss(notice)
                        }
                    }
                }.padding(.vertical, 6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 180).fixedSize(horizontal: false, vertical: true)
        }
    }
}
