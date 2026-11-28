import AppKit
import Testing
import ApronCore
@testable import Sidetable

@Test func completionFindsCaretTokenWithoutChangingOtherText() throws {
    let text = "Hello 👋 @ad and more"
    let position = (text as NSString).range(of: "@ad").upperBound
    let query = try #require(ComposerCompletion.query(in: text, selection: NSRange(location: position, length: 0)))
    #expect(query.marker == "@" && query.text == "ad")
    #expect((text as NSString).replacingCharacters(in: query.range, with: "@ada ") == "Hello 👋 @ada  and more")
    let candidates = [ComposerSuggestion(insertion: "@ada", label: "Ada Lovelace", search: "Ada Lovelace ada"), ComposerSuggestion(insertion: "#ada", label: "Room", search: "ada")]
    #expect(ComposerCompletion.suggestions(for: query, candidates: candidates).map(\.insertion) == ["@ada"])
    for value in ["mail@ada", "https://host", "`@ad", "```swift\n@ad", "hello"] {
        #expect(ComposerCompletion.query(in: value, selection: NSRange(location: (value as NSString).length, length: 0)) == nil)
    }
    #expect(ComposerCompletion.query(in: "@ad", selection: NSRange(location: 2, length: 1)) == nil)
}

@Test func emojiCatalogSupportsAliasesDescriptionsAndSequences() throws {
    #expect(EmojiCatalog.entries.count > 1000)
    #expect(EmojiCatalog.matching("thumbsup").contains { $0.emoji == "👍" })
    #expect(!EmojiCatalog.matching("rocket").isEmpty)
    #expect(EmojiCatalog.matching(" LAUNCH ").contains { $0.emoji == "🚀" })
    #expect(EmojiCatalog.matching("🚀").map(\.emoji) == ["🚀"])
    #expect(EmojiCatalog.matching(" ").count == EmojiCatalog.entries.count)
    #expect(EmojiCatalog.matching("no-such-emoji-search").isEmpty)
    let query = try #require(ComposerCompletion.query(in: ":rocket", selection: NSRange(location: 7, length: 0)))
    #expect(ComposerCompletion.suggestions(for: query, candidates: []).contains { $0.insertion == "🚀" })
    #expect(EmojiCatalog.entries.contains { $0.emoji.unicodeScalars.contains { $0.value == 0x200D } })
}

@MainActor @Test func nativeCompletionInsertionUsesSelectionAndUndo() throws {
    let editor = ComposerTextView()
    editor.allowsUndo = true
    editor.string = "Hello world"
    editor.setSelectedRange(NSRange(location: 6, length: 5))
    editor.insertText("🚀", replacementRange: editor.selectedRange())
    #expect(editor.string == "Hello 🚀")
}

@MainActor @Test func returnAcceptsCompletionBeforeSendingAndEscapeDismisses() throws {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let editor = ComposerTextView()
    window.contentView = editor
    window.makeFirstResponder(editor)
    editor.isEditable = true
    editor.candidates = [ComposerSuggestion(insertion: "@ada", label: "Ada", search: "Ada")]
    var sends = 0
    editor.send = { sends += 1 }
    func key(_ code: UInt16, _ characters: String) throws -> NSEvent {
        try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
    }
    editor.insertText("Hi @ad", replacementRange: NSRange(location: 0, length: 0))
    editor.keyDown(with: try key(36, "\r"))
    #expect(editor.string == "Hi @ada ")
    #expect(sends == 0)
    editor.keyDown(with: try key(36, "\r"))
    #expect(sends == 1)
    editor.insertText("@ad", replacementRange: editor.selectedRange())
    editor.keyDown(with: try key(53, "\u{1b}"))
    editor.keyDown(with: try key(36, "\r"))
    #expect(sends == 2)
}

@MainActor @Test func candidateUpdatesOnlyShowCompletionsForTheFocusedComposer() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let first = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    let second = ComposerTextView(frame: NSRect(x: 0, y: 100, width: 300, height: 100))
    window.contentView?.addSubview(first); window.contentView?.addSubview(second)
    let ada = ComposerSuggestion(insertion: "@ada", label: "Ada", search: "Ada")
    let adam = ComposerSuggestion(insertion: "@adam", label: "Adam", search: "Adam")
    first.candidates = [ada]
    window.makeFirstResponder(first)
    first.insertText("@ad", replacementRange: NSRange(location: 0, length: 0))
    #expect(window.childWindows?.count == 1)
    window.makeFirstResponder(second)
    #expect(window.childWindows?.isEmpty != false)
    first.candidates = [ada, adam]
    #expect(window.childWindows?.isEmpty != false)
    second.insertText("@ad", replacementRange: NSRange(location: 0, length: 0))
    second.candidates = [ada, adam]
    #expect(window.childWindows?.count == 1)
    #expect(window.firstResponder === second)
    second.hideCompletions()
}

@Test func recentEmojisPersistInSelectionOrderWithoutDuplicates() throws {
    let suite = "RecentEmojisTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let history = RecentEmojis(defaults: defaults)
    #expect(history.entries.map(\.emoji) == ["👍", "❤️", "🎉", "👀", "✨", "😀", "🚀"])
    for emoji in ["👍", "🔥", "🚀", "😀", "🎉", "👀", "✨", "❤️", "🚀"] { history.record(emoji) }
    #expect(RecentEmojis(defaults: defaults).entries.map(\.emoji) == ["🚀", "❤️", "✨", "👀", "🎉", "😀", "🔥"])
    history.record("not an emoji")
    #expect(history.entries.first?.emoji == "🚀")
}

@Test func recentEmojisFillUnusedSlotsAndIgnoreStaleEntries() throws {
    let suite = "RecentEmojisTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["unknown", "🚀", "🚀"], forKey: "recentEmojis")
    #expect(RecentEmojis(defaults: defaults).entries.map(\.emoji) == ["🚀", "👍", "❤️", "🎉", "👀", "✨", "😀"])
}

@Test func emojiFavoritesPersistAndScopeCustomKeysToServerAndAccount() throws {
    let suite = "EmojiFavoritesTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = EmojiFavorites(defaults: defaults, scope: "server-a/ada")
    first.toggle("🚀", custom: false)
    first.toggle(":wave:", custom: true)
    #expect(EmojiFavorites(defaults: defaults, scope: "server-a/ada").keys == ["🚀", ":wave:"])
    #expect(EmojiFavorites(defaults: defaults, scope: "server-b/ada").keys == ["🚀"])
    #expect(EmojiFavorites(defaults: defaults, scope: "server-a/bob").keys == ["🚀"])
    first.toggle(":wave:", custom: true)
    #expect(first.keys == ["🚀"])
    first.toggle("not an emoji", custom: false)
    first.toggle(":not valid:", custom: true)
    EmojiFavorites(defaults: defaults).toggle(":unscoped:", custom: true)
    #expect(first.keys == ["🚀"])
}

@MainActor @Test func repeatedPickerInsertionsPreserveFocusAndAdvanceTheCaret() {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let editor = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    let search = NSTextView(frame: NSRect(x: 0, y: 100, width: 300, height: 50))
    window.contentView?.addSubview(editor); window.contentView?.addSubview(search)
    editor.string = "hi "; editor.setSelectedRange(NSRange(location: 3, length: 0))
    window.makeFirstResponder(search)
    let first = ComposerInsertion(text: "👋", focus: false)
    editor.apply(first); editor.apply(first)
    editor.apply(ComposerInsertion(text: ":wave:", focus: false))
    #expect(editor.string == "hi 👋 :wave: ")
    #expect(window.firstResponder === search)
    #expect(editor.selectedRange().location == (editor.string as NSString).length)
    editor.apply(ComposerInsertion(text: "🚀"))
    #expect(editor.string == "hi 👋 :wave: 🚀")
    #expect(window.firstResponder === editor)
}

@MainActor @Test func composerTokensRoundTripRawIDsAndPreserveMarkdownSyntax() throws {
    let raw = "👋 @ada **hello** #1791590929296 *world* `@ada` https://example.com/#1791590929296 [@ada](https://example.com/)"
    let rendered = ComposerPresentation.render(raw, names: ["@ada": "Ada", "#1791590929296": "Release planning"], markdown: true)
    #expect(ComposerPresentation.raw(rendered) == raw)
    var tokens: [String] = []
    rendered.enumerateAttribute(.composerReference, in: NSRange(location: 0, length: rendered.length)) { value, _, _ in
        if let value = value as? String { tokens.append(value) }
    }
    #expect(tokens == ["@ada", "#1791590929296"])
    #expect(rendered.string.contains("**hello**") && rendered.string.contains("*world*") && rendered.string.contains("`@ada`"))
    let bold = (rendered.string as NSString).range(of: "hello").location
    let font = try #require(rendered.attribute(.font, at: bold, effectiveRange: nil) as? NSFont)
    #expect(font == ComposerPresentation.font)
    let range = (raw as NSString).range(of: "#1791590929296")
    let display = ComposerPresentation.displayRange(range, in: rendered)
    #expect(display.length == 1)
    #expect(ComposerPresentation.rawRange(display, in: rendered) == range)
}

@MainActor @Test func composerTokenDeletionCopyUndoAndRedoKeepWireText() throws {
    let editor = ComposerTextView()
    editor.configurePresentation(names: ["@ada": "Ada", "#room": "Planning"], markdown: true)
    editor.setSource("Hi @ada #room")
    let storage = try #require(editor.textStorage)
    editor.setSelectedRange(NSRange(location: 0, length: storage.length))
    let clipboard = NSPasteboard.withUniqueName()
    defer { clipboard.releaseGlobally() }
    #expect(editor.writeSelection(to: clipboard, type: .string))
    #expect(clipboard.string(forType: .string) == "Hi @ada #room")
    editor.setSelectedRange(NSRange(location: storage.length, length: 0))
    let manager = editor.sourceUndoManager
    manager.groupsByEvent = false
    manager.beginUndoGrouping()
    editor.deleteBackward(nil)
    manager.endUndoGrouping()
    #expect(editor.sourceText == "Hi @ada ")
    #expect(manager.canUndo)
    editor.isEditable = false; editor.undo(nil)
    #expect(editor.sourceText == "Hi @ada ")
    editor.isEditable = true
    manager.undo()
    #expect(editor.sourceText == "Hi @ada #room")
    manager.redo()
    #expect(editor.sourceText == "Hi @ada ")
    manager.beginUndoGrouping()
    editor.insertText("**bold**", replacementRange: editor.selectedRange())
    manager.endUndoGrouping()
    #expect(editor.sourceText == "Hi @ada **bold**")
    editor.configurePresentation(names: ["@ada": "Renamed Ada"], markdown: true)
    #expect(editor.sourceText == "Hi @ada **bold**")
    manager.undo()
    #expect(editor.sourceText == "Hi @ada ")
}

@MainActor @Test func composerTokensDoNotEatFollowingTextAndExternalDraftReplacements() throws {
    let editor = ComposerTextView()
    editor.configurePresentation(names: ["@ada": "Ada"], markdown: true)
    editor.setSource("@ada")
    editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
    editor.insertText("x", replacementRange: editor.selectedRange())
    #expect(editor.sourceText == "@adax" && editor.string == "@adax")
    editor.setSource("@ada and more")
    #expect(editor.sourceText == "@ada and more")
    editor.setSource("a different room")
    #expect(editor.sourceText == "a different room" && !editor.sourceUndoManager.canUndo)
}

@MainActor @Test func composerMarkedTextIsNotReformattedAndEditorReturnInsertsNewline() throws {
    let editor = ComposerTextView()
    editor.configurePresentation(names: ["@ada": "Ada"], markdown: true)
    editor.setSource("Hi ")
    editor.setSelectedRange(NSRange(location: 3, length: 0))
    editor.setMarkedText("@ada", selectedRange: NSRange(location: 4, length: 0), replacementRange: editor.selectedRange())
    #expect(editor.hasMarkedText())
    editor.configurePresentation(names: ["@ada": "Renamed Ada"], markdown: true)
    #expect(editor.string == "Hi @ada")
    editor.insertText("@ada", replacementRange: editor.markedRange())
    editor.unmarkText()
    #expect(!editor.hasMarkedText() && editor.sourceText == "Hi @ada")
    #expect(editor.string.contains("\u{fffc}"))
    editor.hideCompletions()
    editor.returnSends = false
    var sends = 0
    editor.send = { sends += 1 }
    let enter = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: 0, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36))
    editor.keyDown(with: enter)
    #expect(editor.sourceText == "Hi @ada\n" && sends == 0)
    #expect(editor.validateMenuItem(NSMenuItem(title: "Undo", action: #selector(ComposerTextView.undo(_:)), keyEquivalent: "z")))
    editor.setContext("another-account/room")
    #expect(!editor.sourceUndoManager.canUndo)
}

@MainActor @Test func composerMarkdownHandlesUnicodeAndWindowsLineEndings() throws {
    let source = "🙂\r\n**bold** @ada\r\n```\r\n@ada\r\n```"
    let rendered = ComposerPresentation.render(source, names: ["@ada": "Ada"], markdown: true)
    #expect(ComposerPresentation.raw(rendered) == source)
    #expect(rendered.string.filter { $0 == "\u{fffc}" }.count == 1)
    let bold = (rendered.string as NSString).range(of: "bold").location
    let font = try #require(rendered.attribute(.font, at: bold, effectiveRange: nil) as? NSFont)
    #expect(font == ComposerPresentation.font)
}

@MainActor @Test func composerStylesOnlyCodeAndKeepsLanguageFencesLiteral() throws {
    let source = "# Heading\n\n**bold** and *italic* with `single`\n\n```swift\nlet user = \"@ada\"\n```"
    let rendered = ComposerPresentation.render(source, names: ["@ada": "Ada"], markdown: true)
    #expect(rendered.string == source)
    #expect(ComposerPresentation.raw(rendered) == source)
    for word in ["Heading", "bold", "italic"] {
        let location = (source as NSString).range(of: word).location
        #expect(rendered.attribute(.font, at: location, effectiveRange: nil) as? NSFont == ComposerPresentation.font)
        #expect(rendered.attribute(.backgroundColor, at: location, effectiveRange: nil) == nil)
    }
    for word in ["single", "swift", "let user", "@ada"] {
        let location = (source as NSString).range(of: word).location
        let font = try #require(rendered.attribute(.font, at: location, effectiveRange: nil) as? NSFont)
        #expect(font == NSFont.monospacedSystemFont(ofSize: 14, weight: .regular))
        #expect(rendered.attribute(.backgroundColor, at: location, effectiveRange: nil) != nil)
    }
}

@MainActor @Test func replyFocusRequestsPreserveDraftAndSelectionAndCanRepeat() async {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    defer { window.close() }
    let editor = ComposerTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
    let other = NSTextView(frame: NSRect(x: 0, y: 100, width: 300, height: 50))
    window.contentView?.addSubview(editor); window.contentView?.addSubview(other)
    editor.setContext("room-a")
    editor.string = "Existing draft"
    editor.setSelectedRange(NSRange(location: 4, length: 3))
    window.makeFirstResponder(other)
    let request = UUID()
    editor.requestFocus(request)
    try? await Task.sleep(for: .milliseconds(20))
    #expect(window.firstResponder === editor)
    #expect(editor.string == "Existing draft")
    #expect(editor.selectedRange() == NSRange(location: 4, length: 3))
    window.makeFirstResponder(other)
    editor.requestFocus(request)
    try? await Task.sleep(for: .milliseconds(20))
    #expect(window.firstResponder === other)
    editor.requestFocus(UUID())
    try? await Task.sleep(for: .milliseconds(20))
    #expect(window.firstResponder === editor)
    window.makeFirstResponder(other)
    editor.requestFocus(UUID())
    editor.setContext("room-b")
    try? await Task.sleep(for: .milliseconds(20))
    #expect(window.firstResponder === other)
}

@MainActor @Test func commandListsParseAndStayWithTheirAccount() {
    let result: JSONObject = ["commands": .array([
        .object(["name": .string("kick"), "description": .string("Remove a user"), "hint": .string("@user [<reason>]"),
                 "uses": .array([.string("room_id"), .string("body.mentions")]), "requires": .array([.string("room_id"), .string("other")])]),
        .object(["name": .string("kick")]), .object(["name": .string("two  spaces")]), .object(["name": .string(" lead")]),
        .object(["name": .number(1)]), .object(["name": .string("help"), "description": .number(2)])
    ])]
    let commands = ServerCommand.list(result)
    #expect(commands.map(\.name) == ["kick", "help"])
    #expect(commands[0].requires == ["room_id"] && commands[1].description == nil)
    let server = ServerModel(ServerProfile(address: "wss://chat.example/", accountID: "ada"))
    server.snapshot.you = ["user_id": .string("ada")]
    server.commandListing = .init(account: "ada", commands: commands, loaded: Date())
    #expect(server.commands.isEmpty)
    server.snapshot.server = ["capabilities": .array([.string("command"), .string("ext:command_list")])]
    #expect(server.commands == commands)
    server.snapshot.you = ["user_id": .string("ben")]
    #expect(server.commands.isEmpty)
    // A command line no longer goes through the flat reference completion.
    #expect(ComposerCompletion.query(in: "/kick", selection: NSRange(location: 5, length: 0)) == nil)
}

@Test func commandCompletionWorksLikeAShell() throws {
    let commands = ServerCommand.list(["commands": .array([
        .object(["name": .string("approve"), "group": .string("member"), "description": .string("Approve the request"),
                 "uses": .array([.string("reply_to")]), "requires": .array([.string("reply_to")])]),
        .object(["name": .string("emoji add"), "group": .string("role"), "description": .string("Add an emoji"), "hint": .string(":<name>:")]),
        .object(["name": .string("emoji remove"), "group": .string("role"), "description": .string("Remove an emoji")]),
        .object(["name": .string("help"), "group": .string("all"), "description": .string("List commands")]),
        .object(["name": .string("kick"), "group": .string("admin"), "hint": .string("@user [<reason>]"),
                 "uses": .array([.string("room_id"), .string("body.mentions")]), "requires": .array([.string("room_id"), .string("body.mentions")])]),
        .object(["name": .string("server"), "group": .string("admin"), "description": .string("Show the server")]),
        .object(["name": .string("server title"), "group": .string("admin"), "hint": .string("[<text>]")])
    ])])
    let context = CommandContext(commands: commands)
    let members = [ComposerSuggestion(insertion: "@ada", label: "Ada Lovelace · @ada", search: "Ada Lovelace ada"),
                   ComposerSuggestion(insertion: "@ben", label: "Ben Carter · @ben", search: "Ben Carter ben"),
                   ComposerSuggestion(insertion: "#general", label: "#General", search: "General general")]
    func state(_ line: String, _ context: CommandContext = context) throws -> CommandCompletion.State {
        try #require(CommandCompletion.state(line: line, context: context, members: members))
    }
    #expect(CommandCompletion.state(line: "//x", context: context, members: members) == nil)
    #expect(CommandCompletion.state(line: "/a\nb", context: context, members: members) == nil)
    #expect(CommandCompletion.state(line: "/", context: CommandContext(), members: members) == nil)

    // The first level: one entry per first word, grouped all, member, role, admin.
    let top = try state("/")
    #expect(top.items.map(\.label) == ["help", "approve", "emoji", "kick", "server"])
    #expect(top.grouped && top.crumbs.isEmpty)
    let emoji = try #require(top.items.first { $0.label == "emoji" })
    #expect(emoji.more == 2 && emoji.command == nil && emoji.detail == "add, remove")
    #expect(top.items.first { $0.label == "approve" }?.blocked == true)
    #expect(try state("/", CommandContext(commands: commands, replying: true)).items.first { $0.label == "approve" }?.blocked == false)
    #expect(top.items.first { $0.label == "server" }?.more == 1)

    // Tab completes the shared prefix, then descends.
    #expect(CommandCompletion.tab(line: "/e", state: try state("/e"), selected: 0) == "/emoji ")
    let level = try state("/emoji ")
    #expect(level.crumbs == ["emoji"] && !level.grouped && level.items.map(\.label) == ["add", "remove"])
    #expect(CommandCompletion.tab(line: "/emoji ", state: level, selected: 1) == "/emoji remove ")
    #expect(try state("/emoji r").items.map(\.label) == ["remove"] && (try state("/emoji r")).items[0].typed == 1)
    #expect(CommandCompletion.back(line: "/emoji remove ") == "/emoji ")
    #expect(CommandCompletion.back(line: "/emoji ") == "/")
    // `server` is a command and has words below it.
    #expect(try state("/server ").items.map(\.label) == ["title"])

    // A whole command shows its hint after the caret, and its members.
    #expect(try state("/emoji add").ghost == " :<name>:")
    #expect(try state("/emoji add ").ghost == ":<name>:")
    #expect(try state("/emoji add :x:").ghost == nil)
    let kick = try state("/kick ")
    #expect(kick.arguments && kick.crumbs == ["kick"] && kick.items.map(\.label) == ["@ada", "@ben"])
    #expect(try state("/kick @b").items.map(\.label) == ["@ben"])
    #expect(try state("/kick ca").items.map(\.label) == ["@ben"])
    #expect(CommandCompletion.accept(line: "/kick @b", item: (try state("/kick @b")).items[0]) == "/kick @ben ")
    #expect(try state("/kick @ben ").items.isEmpty)
    #expect(try state("/kick @ben @ad").items.map(\.label) == ["@ada"])
    let help = try state("/help ")
    #expect(help.arguments && help.items.isEmpty && help.command?.name == "help")
    #expect(CommandCompletion.needs(commands[4], context: context, line: "/kick ").map(\.met) == [false])
    let avatar = ServerCommand(name: "emoji add", requires: ["body.embeds"])
    let adding = CommandContext(commands: commands.map { $0.name == "emoji add" ? avatar : $0 })
    let needsFile = try state("/emoji add ", adding)
    #expect(CommandCompletion.needsAttachment(needsFile, context: adding))
    var attached = adding; attached.files = ["party.png"]
    #expect(!CommandCompletion.needsAttachment(needsFile, context: attached))
    #expect(!CommandCompletion.needsAttachment(try state("/emoji ", adding), context: adding))
    #expect(CommandCompletion.needs(commands[4], context: context, line: "/kick @ada").map(\.met) == [true])
}
