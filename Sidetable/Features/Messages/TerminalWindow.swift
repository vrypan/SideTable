import SwiftUI
import AppKit
import ApronCore

@MainActor final class TerminalWindows: NSObject, NSWindowDelegate {
    private var windows: [String: NSWindow] = [:]
    var count: Int { windows.count }
    func open(server: ServerModel, messageID: String, embedID: String) {
        let key = messageID + "/" + embedID
        if let window = windows[key] { window.makeKeyAndOrderFront(nil); return }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 850, height: 800),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Terminal Output — " + server.displayTitle
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: TerminalWindowContent(server: server, messageID: messageID, embedID: embedID))
        window.delegate = self; windows[key] = window
        window.center(); window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        window.contentView = nil // Cancels the SwiftUI stream task and releases its server.
        windows = windows.filter { $0.value !== window }
    }
    func closeAll() { for window in Array(windows.values) { window.close() }; windows.removeAll() }
}

struct TerminalWindowContent: View {
    @Bindable var server: ServerModel
    let messageID: String
    let embedID: String
    @State private var reader = LiveTextReader()
    @State private var retry = 0
    private var embed: JSONObject? {
        guard let message = server.snapshot.store.messages[messageID], !message.bool("deleted") else { return nil }
        return message.object("body").objects("embeds").first { $0.string("embed_id") == embedID && $0.string("kind") == "terminal" }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let embed {
                HStack {
                    Text(userText: embed.string("title") ?? "Terminal output").font(.headline)
                    Spacer()
                    Text(reader.snapshot.status).font(.caption).foregroundStyle(.secondary)
                    if embed.string("output") == nil && reader.snapshot.ended {
                        Button("Reconnect") { retry += 1 }.disabled(server.snapshot.phase != .ready)
                    }
                    Button("Copy Output") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(reader.snapshot.terminal.plainText, forType: .string)
                    }
                }.padding(12)
                TerminalScreenView(screen: reader.snapshot.terminal)
                    .task(id: taskKey(embed)) {
                        await reader.run(embed: embed, endpoint: URL(string: server.profile.address)!, active: server.snapshot.phase == .ready && !server.cached, scope: server.account)
                    }
            } else {
                ContentUnavailableView("Output unavailable", systemImage: "terminal", description: Text("This message or its terminal embed was removed."))
            }
        }.frame(minWidth: 400, minHeight: 240)
    }
    private func taskKey(_ embed: JSONObject) -> LiveTextTaskKey {
        LiveTextTaskKey(embed: embed, account: server.account, active: server.snapshot.phase == .ready && !server.cached, retry: retry)
    }
}

struct TerminalScreenView: NSViewRepresentable {
    let screen: TerminalScreen
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasHorizontalScroller = true; scroll.hasVerticalScroller = true; scroll.autohidesScrollers = true
        scroll.drawsBackground = true; scroll.backgroundColor = .black
        let text = NSTextView()
        text.isEditable = false; text.isSelectable = true; text.isRichText = true
        text.drawsBackground = true; text.backgroundColor = .black
        text.textContainerInset = NSSize(width: 12, height: 12)
        text.isHorizontallyResizable = true; text.isVerticallyResizable = true
        text.textContainer?.widthTracksTextView = false
        text.textContainer?.containerSize = NSSize(width: 2000, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = text
        return scroll
    }
    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, context.coordinator.screen != screen else { return }
        context.coordinator.screen = screen
        let font = NSFont.monospacedSystemFont(ofSize: 14, weight: .regular)
        let output = NSMutableAttributedString(string: "")
        let paragraph = NSMutableParagraphStyle()
        paragraph.minimumLineHeight = 18; paragraph.maximumLineHeight = 18
        for r in 0..<screen.usedRows {
            for c in 0..<TerminalScreen.columns {
                let cell = screen.cells[r * TerminalScreen.columns + c]
                if cell.continuation { continue }
                var fg = color(cell.style.foreground ?? 0xdddddd), bg = color(cell.style.background ?? 0x000000)
                if cell.style.inverse { swap(&fg, &bg) }; if cell.style.hidden { fg = bg }
                if cell.style.faint { fg = fg.withAlphaComponent(0.55) }
                var cellFont = cell.style.bold ? NSFont.monospacedSystemFont(ofSize: 14, weight: .bold) : font
                if cell.style.italic { cellFont = NSFontManager.shared.convert(cellFont, toHaveTrait: .italicFontMask) }
                var attrs: [NSAttributedString.Key: Any] = [.font: cellFont, .foregroundColor: fg, .backgroundColor: bg, .paragraphStyle: paragraph]
                if cell.style.underline { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
                if cell.style.strike { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                output.append(NSAttributedString(string: cell.text, attributes: attrs))
            }
            if r + 1 < screen.usedRows { output.append(NSAttributedString(string: "\n", attributes: [.font: font, .paragraphStyle: paragraph])) }
        }
        let selection = view.selectedRange()
        view.textStorage?.setAttributedString(output)
        let location = min(selection.location, output.length)
        view.setSelectedRange(NSRange(location: location, length: min(selection.length, output.length - location)))
        view.layoutManager?.ensureLayout(for: view.textContainer!)
        let width = ("M" as NSString).size(withAttributes: [.font: font]).width * 80 + 40
        view.setFrameSize(NSSize(width: width, height: max(scroll.contentSize.height, CGFloat(screen.usedRows) * 18 + 24)))
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var screen: TerminalScreen? }
    private func color(_ value: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255, green: CGFloat((value >> 8) & 255) / 255, blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}
