import AppKit
import Quartz
import SwiftUI

struct NativeComposer: NSViewRepresentable {
    @Binding var text: String
    let placeholder: String
    let enabled: Bool
    var candidates: [ComposerSuggestion] = []
    var commands = CommandContext()
    /// Opens the file chooser, where the conversation accepts attachments.
    var attach: (() -> Void)? = nil
    /// Removes the staged file at an index of `commands.files`.
    var detach: ((Int) -> Void)? = nil
    var insertion: ComposerInsertion?
    var referenceNames: [String: String] = [:]
    var markdown = true
    var returnSends = true
    var contextID: String? = nil
    var autofocus = false
    var focusRequest: UUID?
    var acceptsAttachments = false
    var pasteFiles: ([StagedFile]) -> Void = { _ in }
    var pasteError: (String) -> Void = { _ in }
    var focused: () -> Void = {}
    var send: () -> Void
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false; scroll.hasVerticalScroller = true
        let editor = ComposerTextView()
        editor.isRichText = true; editor.drawsBackground = false; editor.font = .systemFont(ofSize: 14)
        editor.textColor = .labelColor; editor.insertionPointColor = .labelColor
        editor.isVerticallyResizable = true; editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 2, height: 6)
        editor.setContext(contextID)
        editor.configurePresentation(names: referenceNames, markdown: markdown)
        editor.returnSends = returnSends
        editor.focusOnAttach = autofocus
        editor.delegate = context.coordinator
        editor.candidates = candidates; editor.commands = commands; editor.attach = attach; editor.detach = detach
        editor.acceptsAttachments = acceptsAttachments; editor.pasteFiles = pasteFiles; editor.pasteError = pasteError
        editor.focused = focused
        editor.send = send; editor.placeholder = placeholder
        editor.setAccessibilityLabel("Message composer")
        editor.setAccessibilityIdentifier("messageComposer")
        scroll.documentView = editor
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = view.documentView as? ComposerTextView else { return }
        editor.setContext(contextID)
        editor.configurePresentation(names: referenceNames, markdown: markdown)
        editor.setSource(text)
        editor.returnSends = returnSends
        editor.candidates = candidates; editor.commands = commands; editor.attach = attach; editor.detach = detach
        editor.acceptsAttachments = acceptsAttachments; editor.pasteFiles = pasteFiles; editor.pasteError = pasteError
        editor.focused = focused
        editor.isEditable = enabled; editor.send = send; editor.placeholder = placeholder; editor.needsDisplay = true
        if let insertion { editor.apply(insertion) }
        if let focusRequest { editor.requestFocus(focusRequest) }
        if !enabled { editor.hideCompletions() }
    }
    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        (view.documentView as? ComposerTextView)?.hideCompletions()
    }
    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: NativeComposer
        init(_ parent: NativeComposer) { self.parent = parent }
        func textViewDidChangeSelection(_ notification: Notification) {
            (notification.object as? ComposerTextView)?.selectionDidChange()
        }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? ComposerTextView else { return }
            parent.text = editor.sourceText; editor.needsDisplay = true
        }
    }
}

final class ComposerTextView: NSTextView {
    var focusOnAttach = false
    // NSTextView claims Quick Look for its own attachments; while focused it
    // would take over an attachment preview and show "No items selected".
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { false }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let pendingFocusRequest { focusWhenReady(pendingFocusRequest) }
        guard focusOnAttach, window != nil else { return }
        focusOnAttach = false
        DispatchQueue.main.async { [weak self] in
            guard let self, let window = self.window, self.isEditable else { return }
            window.makeFirstResponder(self)
            self.setSelectedRange(NSRange(location: self.string.utf16.count, length: 0))
        }
    }

    private var lastFocusRequest: UUID?
    private var pendingFocusRequest: UUID?

    func requestFocus(_ request: UUID) {
        guard lastFocusRequest != request else { return }
        lastFocusRequest = request
        pendingFocusRequest = request
        focusWhenReady(request)
    }

    private func focusWhenReady(_ request: UUID) {
        guard window != nil else { return }
        // Wait until the reply banner's layout and any context menu dismissal finish.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingFocusRequest == request,
                  let window = self.window, self.isEditable else { return }
            self.pendingFocusRequest = nil
            window.makeFirstResponder(self)
        }
    }

    var returnSends = true
    private var presentationEnabled = false
    private var referenceNames: [String: String] = [:]
    private var markdown = true
    private var rendering = false
    private let sourceUndo = UndoManager()
    private struct SourceState { let text: String; let selection: NSRange }
    private var beforeEdit: SourceState?
    // AppKit's range-based undo cannot survive attachment compaction. Register only raw snapshots.
    override var undoManager: UndoManager? { presentationEnabled ? nil : super.undoManager }
    var sourceUndoManager: UndoManager { sourceUndo }
    private var sourceContext: String?
    func setContext(_ context: String?) {
        guard sourceContext != context else { return }
        pendingFocusRequest = nil
        sourceContext = context; sourceUndo.removeAllActions(); beforeEdit = nil; hideCompletions()
    }
    @objc func undo(_ sender: Any?) { if isEditable && sourceUndo.canUndo { sourceUndo.undo() } }
    @objc func redo(_ sender: Any?) { if isEditable && sourceUndo.canRedo { sourceUndo.redo() } }
    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if presentationEnabled, menuItem.action == #selector(undo(_:)) { return isEditable && sourceUndo.canUndo }
        if presentationEnabled, menuItem.action == #selector(redo(_:)) { return isEditable && sourceUndo.canRedo }
        return super.validateMenuItem(menuItem)
    }
    var sourceText: String { presentationEnabled ? textStorage.map(ComposerPresentation.raw) ?? string : string }
    var sourceSelection: NSRange { presentationEnabled ? textStorage.map { ComposerPresentation.rawRange(selectedRange(), in: $0) } ?? selectedRange() : selectedRange() }
    func configurePresentation(names: [String: String], markdown: Bool) {
        let changed = !presentationEnabled || referenceNames != names || self.markdown != markdown
        if !presentationEnabled { sourceUndo.levelsOfUndo = 100 }
        presentationEnabled = true; allowsUndo = false; isRichText = true; importsGraphics = false
        referenceNames = names; self.markdown = markdown
        if changed { renderSource() }
    }
    func setSource(_ text: String) {
        guard !hasMarkedText(), sourceText != text else { return }
        textStorage?.setAttributedString(NSAttributedString(string: text, attributes: ComposerPresentation.attributes))
        sourceUndo.removeAllActions(); beforeEdit = nil; renderSource()
    }
    private func renderSource() {
        guard presentationEnabled, !rendering, !hasMarkedText(), let storage = textStorage else { return }
        let text = sourceText, selection = sourceSelection
        rendering = true
        effectiveAppearance.performAsCurrentDrawingAppearance {
            storage.setAttributedString(ComposerPresentation.render(text, names: referenceNames, markdown: markdown))
        }
        setSelectedRange(ComposerPresentation.displayRange(selection, in: storage))
        typingAttributes = ComposerPresentation.attributes
        rendering = false; needsDisplay = true
    }
    override func shouldChangeText(in affectedCharRange: NSRange, replacementString: String?) -> Bool {
        let allowed = super.shouldChangeText(in: affectedCharRange, replacementString: replacementString)
        if allowed, presentationEnabled, !rendering, beforeEdit == nil {
            beforeEdit = SourceState(text: sourceText, selection: sourceSelection)
        }
        return allowed
    }
    private func restore(_ state: SourceState) {
        let inverse = SourceState(text: sourceText, selection: sourceSelection)
        sourceUndo.registerUndo(withTarget: self) { $0.restore(inverse) }
        textStorage?.setAttributedString(NSAttributedString(string: state.text, attributes: ComposerPresentation.attributes))
        setSelectedRange(state.selection)
        beforeEdit = nil; renderSource(); super.didChangeText(); hideCompletions()
    }
    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        if presentationEnabled {
            let text = (insertString as? NSAttributedString)?.string ?? (insertString as? String ?? "")
            super.insertText(NSAttributedString(string: text, attributes: ComposerPresentation.attributes), replacementRange: replacementRange)
        } else { super.insertText(insertString, replacementRange: replacementRange) }
    }
    override func writeSelection(to pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        guard presentationEnabled, let storage = textStorage else { return super.writeSelection(to: pasteboard, type: type) }
        guard type == .string else { return false }
        return pasteboard.setString(ComposerPresentation.raw(storage.attributedSubstring(from: selectedRange())), forType: .string)
    }
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { presentationEnabled ? [.string] : super.writablePasteboardTypes }
    override func unmarkText() { super.unmarkText(); if presentationEnabled { finishPresentationEdit() } }
    private func finishPresentationEdit() {
        guard !hasMarkedText() else { return }
        if let before = beforeEdit {
            beforeEdit = nil
            if before.text != sourceText { sourceUndo.registerUndo(withTarget: self) { $0.restore(before) } }
        }
        renderSource()
    }


    func apply(_ insertion: ComposerInsertion) {
        guard lastInsertionID != insertion.id else { return }
        lastInsertionID = insertion.id
        if insertion.focus { window?.makeFirstResponder(self) }
        insertText(CustomEmojiText.insertion(insertion.text, into: sourceText, range: sourceSelection), replacementRange: selectedRange())
    }

    var candidates: [ComposerSuggestion] = [] {
        didSet { if candidates != oldValue { refreshCompletions() } }
    }
    var commands = CommandContext() {
        didSet {
            guard commands != oldValue else { return }
            // A file just attached for a command that now has everything it needs:
            // close the popover, uncovering the attachment, so Return sends.
            if oldValue.files.isEmpty, !commands.files.isEmpty, let state = currentCommandState(),
               let command = state.command, state.items.isEmpty, command.uses.contains("body.embeds"),
               CommandCompletion.needs(command, context: commands, line: commandLine ?? "").allSatisfy(\.met) {
                commandDismissed = true; hideCompletions(); return
            }
            refreshCompletions()
        }
    }
    var attach: (() -> Void)?
    var detach: ((Int) -> Void)?
    /// Shell-like command completion, while the first line is a command.
    private var commandState: CommandCompletion.State?
    private var commandDismissed = false
    private var commandGhost: String?
    /// The source text before the caret, while there is no selection.
    private var commandLine: String? {
        let selection = sourceSelection
        guard selection.length == 0, selection.location != NSNotFound, selection.location <= (sourceText as NSString).length else { return nil }
        return (sourceText as NSString).substring(to: selection.location)
    }
    private func currentCommandState() -> CommandCompletion.State? {
        // Without a command list there is nothing to complete; skip reading the draft.
        guard !commands.commands.isEmpty else { return nil }
        return commandLine.flatMap { CommandCompletion.state(line: $0, context: commands, members: candidates) }
    }
    /// What the command popover last showed, to skip rebuilding it unchanged.
    private var shownCommand: ShownCommand?
    private struct ShownCommand: Equatable {
        let state: CommandCompletion.State
        let selected: Int
        let context: CommandContext
        let line: String
    }
    private var commandColored = false
    var lastInsertionID: UUID?
    private var completionPanel: CompletionPanel?
    private var suggestions: [ComposerSuggestion] = []
    private var completionQuery: ComposerCompletion.Query?
    private var selectedSuggestion = 0
    var focused: (() -> Void)?
    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result {
            focused?()
            // Coming back from the file chooser: show the command's completion again.
            DispatchQueue.main.async { [weak self] in self?.refreshCompletions() }
        }
        return result
    }
    var send: (() -> Void)?
    var placeholder = ""
    var acceptsAttachments = false { didSet { if acceptsAttachments != oldValue { updateDragTypeRegistration() } } }
    var pasteFiles: (([StagedFile]) -> Void)?
    var pasteError: ((String) -> Void)?
    // The composer is above the panel's drop target, so it takes dropped files
    // and images itself, by the same rules (DroppedAttachments).
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] {
        let types = super.acceptableDragTypes
        guard acceptsAttachments else { return types }
        return types + ([.fileURL] + DroppedAttachments.imagePasteboardTypes).filter { !types.contains($0) }
    }
    private func dropsAttachments(_ sender: NSDraggingInfo) -> Bool {
        isEditable && acceptsAttachments && pasteFiles != nil && DroppedAttachments.hasAttachments(sender.draggingPasteboard)
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropsAttachments(sender) ? .copy : super.draggingEntered(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dropsAttachments(sender) ? .copy : super.draggingUpdated(sender)
    }
    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropsAttachments(sender) || super.prepareForDragOperation(sender)
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard dropsAttachments(sender), let pasteFiles else { return super.performDragOperation(sender) }
        do {
            let files = try DroppedAttachments.files(from: sender.draggingPasteboard)
            guard !files.isEmpty else { return false }
            if hasMarkedText() { unmarkText() }
            hideCompletions()
            pasteFiles(files)
        } catch { pasteError?(error.localizedDescription) }
        return true
    }
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        // AppKit validates Paste before dispatching it. A plain-text view must
        // advertise image support or image-only clipboard contents just beep.
        let types: [NSPasteboard.PasteboardType] = presentationEnabled ? [.string] : super.readablePasteboardTypes
        guard acceptsAttachments else { return types }
        return [.fileURL, .png, .tiff] + types.filter { ![.fileURL, .png, .tiff].contains($0) }
    }
    override func paste(_ sender: Any?) {
        if !stageAttachments(from: .general) { super.paste(sender) }
    }
    override func readSelection(from pasteboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        if stageAttachments(from: pasteboard) { return true }
        if presentationEnabled {
            guard let text = pasteboard.string(forType: .string) else { return false }
            insertText(text, replacementRange: selectedRange()); return true
        }
        return super.readSelection(from: pasteboard, type: type)
    }
    private func stageAttachments(from pasteboard: NSPasteboard) -> Bool {
        guard isEditable, acceptsAttachments, let pasteFiles else { return false }
        do {
            let files = try ClipboardAttachments.files(from: pasteboard)
            guard !files.isEmpty else { return false }
            // Typing (including inline predictions) can leave marked text. Keep the
            // draft intact instead of falling back to AppKit's file-path insertion.
            if hasMarkedText() { unmarkText() }
            hideCompletions()
            pasteFiles(files)
        } catch { pasteError?(error.localizedDescription) }
        return true
    }
    override func keyDown(with event: NSEvent) {
        if presentationEnabled, event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "z" {
            if event.modifierFlags.contains(.shift) { redo(nil) } else { undo(nil) }; return
        }
        if !hasMarkedText(), event.keyCode == 48, let line = commandLine, let state = currentCommandState() {
            // Tab completes or descends, Shift-Tab goes up a level, as in a shell.
            commandDismissed = false
            if event.modifierFlags.contains(.shift) { replaceCommandLine(CommandCompletion.back(line: line)) }
            else if commandState == nil { refreshCompletions() }
            else if let attach, CommandCompletion.needsAttachment(state, context: commands) { attach() }
            else if let next = CommandCompletion.tab(line: line, state: state, selected: selectedSuggestion) { replaceCommandLine(next) }
            return
        }
        if !hasMarkedText(), let state = commandState {
            switch event.keyCode {
            case 53: commandDismissed = true; hideCompletions(); return
            case 125 where !state.items.isEmpty: selectedSuggestion = (selectedSuggestion + 1) % state.items.count; showCompletions(); return
            case 126 where !state.items.isEmpty: selectedSuggestion = (selectedSuggestion + state.items.count - 1) % state.items.count; showCompletions(); return
            case 36, 76 where !state.items.isEmpty && !event.modifierFlags.contains(.shift):
                // A line that already names the selected command sends, as Return in a shell runs it.
                let item = state.items.indices.contains(selectedSuggestion) ? state.items[selectedSuggestion] : nil
                if let item, item.kind == .word, item.command != nil, "/" + item.full == commandLine { break }
                chooseCommand(selectedSuggestion); return
            default: break
            }
        }
        if !hasMarkedText(), !suggestions.isEmpty {
            switch event.keyCode {
            case 53: hideCompletions(); return
            case 125: selectedSuggestion = (selectedSuggestion + 1) % suggestions.count; showCompletions(); return
            case 126: selectedSuggestion = (selectedSuggestion + suggestions.count - 1) % suggestions.count; showCompletions(); return
            case 48: chooseCompletion(selectedSuggestion); return
            case 36, 76:
                if !event.modifierFlags.contains(.shift) { chooseCompletion(selectedSuggestion); return }
            default: break
            }
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            if hasMarkedText() { super.keyDown(with: event); return }
            if event.modifierFlags.contains(.shift) || !returnSends { insertNewlineIgnoringFieldEditor(nil); return }
            if isEditable { send?() }; return
        }
        super.keyDown(with: event)
    }
    override func didChangeText() {
        if presentationEnabled { finishPresentationEdit() }
        super.didChangeText()
        commandDismissed = false
        refreshCompletions()
    }
    override func resignFirstResponder() -> Bool {
        hideCompletions()
        return super.resignFirstResponder()
    }
    private func refreshCompletions() {
        updateCommandStyling()
        guard let window, window.firstResponder === self, isEditable, !hasMarkedText() else { hideCompletions(); return }
        let reference = ComposerCompletion.query(in: sourceText, selection: sourceSelection)
        // Command words and members come first; other references (rooms, emoji,
        // mentions in commands that list no members) use the usual completion.
        if !commandDismissed, let state = currentCommandState(),
           !(state.arguments && state.items.isEmpty && reference != nil) {
            if commandState?.items.map(\.id) != state.items.map(\.id) { selectedSuggestion = 0 }
            completionQuery = nil; suggestions = []
            commandState = state
            if state.items.isEmpty && state.command == nil { hideCompletions() } else { showCompletions() }
            return
        }
        commandState = nil
        guard let query = reference else { hideCompletions(); return }
        completionQuery = query
        suggestions = ComposerCompletion.suggestions(for: query, candidates: candidates)
        selectedSuggestion = 0
        if suggestions.isEmpty { hideCompletions() } else { showCompletions() }
    }
    func selectionDidChange() {
        guard !rendering else { return }
        if commandState != nil || currentCommandState() != nil { refreshCompletions(); return }
        if let completionQuery, completionQuery != ComposerCompletion.query(in: sourceText, selection: sourceSelection) { hideCompletions() }
    }
    func hideCompletions() {
        if let panel = completionPanel { panel.parent?.removeChildWindow(panel); panel.orderOut(nil) }
        completionPanel = nil; suggestions = []; completionQuery = nil; commandState = nil; shownCommand = nil
    }
    /// Replaces the text before the caret with a completed command line.
    private func replaceCommandLine(_ line: String) {
        let selection = sourceSelection
        let range = NSRange(location: 0, length: selection.location)
        let display = textStorage.map { ComposerPresentation.displayRange(range, in: $0) } ?? range
        window?.makeFirstResponder(self)
        insertText(line, replacementRange: display)
    }
    private func chooseCommand(_ index: Int) {
        guard let state = commandState, let line = commandLine, state.items.indices.contains(index),
              let next = CommandCompletion.accept(line: line, item: state.items[index]) else { return }
        replaceCommandLine(next)
    }
    /// Colors the command name and shows its hint after the caret, as a shell does.
    private func updateCommandStyling() {
        guard let layoutManager, let storage = textStorage else { return }
        // Nothing to style, and nothing styled before: the usual case for a message.
        if commands.commands.isEmpty, !commandColored, commandGhost == nil { return }
        let whole = NSRange(location: 0, length: storage.length)
        if commandColored { layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: whole) }
        commandColored = false
        let text = sourceText
        let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let state = CommandCompletion.state(line: firstLine, context: commands, members: [])
        var ghost: String?
        if let command = state?.command {
            let range = NSRange(location: 0, length: ("/" + command.name as NSString).length)
            layoutManager.addTemporaryAttribute(.foregroundColor, value: NSColor.controlAccentColor,
                forCharacterRange: ComposerPresentation.displayRange(range, in: storage))
            commandColored = true
            let caret = sourceSelection
            if caret.length == 0, caret.location == (text as NSString).length, firstLine == text { ghost = state?.ghost }
        }
        if ghost != commandGhost { commandGhost = ghost; needsDisplay = true }
    }
    private func chooseCompletion(_ index: Int) {
        guard let query = completionQuery, suggestions.indices.contains(index),
              query == ComposerCompletion.query(in: sourceText, selection: sourceSelection) else { hideCompletions(); return }
        if query.marker == ":" { RecentEmojis().record(suggestions[index].insertion) }
        let replacement = suggestions[index].insertion + " "
        hideCompletions()
        window?.makeFirstResponder(self)
        let range = textStorage.map { ComposerPresentation.displayRange(query.range, in: $0) } ?? query.range
        insertText(replacement, replacementRange: range)
    }
    private func showCommandCompletions(_ state: CommandCompletion.State) {
        guard let window, let line = commandLine else { return }
        // A keystroke refreshes twice, for the text and for the caret; build once.
        let shown = ShownCommand(state: state, selected: selectedSuggestion, context: commands, line: line)
        if completionPanel != nil, shownCommand == shown { return }
        shownCommand = shown
        let panel = completionPanel ?? CompletionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let start = firstRect(forCharacterRange: NSRange(location: 0, length: 0), actualRange: nil)
        let screen = window.screen?.visibleFrame ?? window.frame
        // Use the room above the composer, so every command fits when it can.
        let room = screen.maxY - (start.maxY + 6) - CommandCompletionView.chromeHeight
        let host = NSHostingView(rootView: CommandCompletionView(state: state, selected: selectedSuggestion, context: commands, line: line,
                                                                 maxListHeight: max(CommandCompletionView.minimumListHeight, room),
                                                                 attach: attach, detach: detach) { [weak self] in
            self?.chooseCommand($0)
        })
        panel.contentView = host
        panel.hasShadow = true; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hidesOnDeactivate = true
        let size = host.fittingSize
        panel.setFrame(NSRect(x: min(max(start.minX - 6, screen.minX), screen.maxX - size.width),
            y: min(start.maxY + 6, screen.maxY - size.height), width: size.width, height: size.height), display: true)
        if completionPanel == nil { window.addChildWindow(panel, ordered: .above); completionPanel = panel }
        panel.orderFront(nil)
    }
    private func showCompletions() {
        if let commandState { showCommandCompletions(commandState); return }
        guard let window, let query = completionQuery else { return }
        let panel = completionPanel ?? CompletionPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let items = suggestions
        let selected = selectedSuggestion
        panel.contentView = NSHostingView(rootView: VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                Button { [weak self] in self?.chooseCompletion(index) } label: {
                    Text(item.label).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(7)
                        .background(index == selected ? Color.accentColor.opacity(0.2) : .clear)
                }.buttonStyle(.plain)
            }
        }.padding(4).frame(width: 320).background(Color(nsColor: .windowBackgroundColor)))
        panel.hasShadow = true; panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hidesOnDeactivate = true
        let height = CGFloat(items.count * 30 + 8)
        let displayRange = textStorage.map { ComposerPresentation.displayRange(query.range, in: $0) } ?? query.range
        let caret = firstRect(forCharacterRange: NSRange(location: displayRange.location, length: 0), actualRange: nil)
        let screen = window.screen?.visibleFrame ?? window.frame
        panel.setFrame(NSRect(x: min(max(caret.minX, screen.minX), screen.maxX - 320),
            y: min(caret.maxY + 4, screen.maxY - height), width: 320, height: height), display: true)
        if completionPanel == nil { window.addChildWindow(panel, ordered: .above); completionPanel = panel }
        panel.orderFront(nil)
    }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); renderSource() }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if string.isEmpty {
            (placeholder as NSString).draw(at: NSPoint(x: 7, y: 6), withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor])
        }
        if let commandGhost, let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 {
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: storage.length - 1, length: 1), actualCharacterRange: nil)
            let last = layoutManager.boundingRect(forGlyphRange: glyphs, in: textContainer)
            (commandGhost as NSString).draw(at: NSPoint(x: last.maxX + textContainerOrigin.x, y: last.minY + textContainerOrigin.y),
                withAttributes: [.font: font ?? NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.placeholderTextColor])
        }
    }
}

private final class CompletionPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The command completion popover: a breadcrumb of the typed words, the
/// current level's words or members, the selected command's usage, and keys.
struct CommandCompletionView: View {
    let state: CommandCompletion.State
    let selected: Int
    let context: CommandContext
    let line: String
    var maxListHeight: CGFloat = 480
    var attach: (() -> Void)? = nil
    var detach: ((Int) -> Void)? = nil
    let choose: (Int) -> Void

    /// Breadcrumb, usage strip, key legend and dividers, around the list.
    static let chromeHeight: CGFloat = 150
    static let minimumListHeight: CGFloat = 140
    private let mono = Font.system(size: 13, design: .monospaced)
    private let rowHeight: CGFloat = 28, headerHeight: CGFloat = 24

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            crumbs.padding(.horizontal, 12).padding(.vertical, 7)
            if !state.items.isEmpty {
                Divider()
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(state.items.enumerated()), id: \.element.id) { index, item in
                                if state.grouped, let group = item.group, index == 0 || state.items[index - 1].group != group {
                                    Text(group.uppercased()).font(.system(size: 10, weight: .medium)).tracking(0.6)
                                        .foregroundStyle(.tertiary).frame(height: headerHeight, alignment: .bottomLeading)
                                        .padding(.leading, 10)
                                }
                                row(item, index: index).id(item.id)
                            }
                        }.padding(4)
                    }
                    .frame(height: min(listHeight, maxListHeight))
                    .onAppear {
                        guard state.items.indices.contains(selected) else { return }
                        // After layout, or the scroll view has no content to move yet.
                        let id = state.items[selected].id
                        DispatchQueue.main.async { proxy.scrollTo(id) }
                    }
                }
            }
            if let usage {
                Divider()
                usage.padding(.horizontal, 12).padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.025))
            }
            Divider()
            keys.padding(.horizontal, 12).padding(.vertical, 6)
        }
        .frame(width: 520)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.1)))
    }

    private var listHeight: CGFloat {
        let headers = state.grouped ? Set(state.items.compactMap(\.group)).count : 0
        return CGFloat(state.items.count) * rowHeight + CGFloat(headers) * headerHeight + 8
    }

    private var crumbs: some View {
        HStack(spacing: 6) {
            Text("/").font(mono.weight(.semibold))
            ForEach(Array(state.crumbs.enumerated()), id: \.offset) { _, word in
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                Text(word).font(mono.weight(.medium))
            }
            if state.arguments, !state.items.isEmpty {
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                Text("members").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            Spacer()
            if !state.items.isEmpty { Text(count).font(.system(size: 11)).foregroundStyle(.tertiary) }
        }
    }

    private var count: String {
        let n = state.items.count
        if state.arguments { return n == 1 ? "1 person" : "\(n) people" }
        return n == 1 ? "1 command" : "\(n) commands"
    }

    @ViewBuilder private func row(_ item: CommandCompletion.Item, index: Int) -> some View {
        Button { choose(index) } label: {
            HStack(spacing: 12) {
                switch item.kind {
                case .member:
                    let initials = item.detail.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined()
                    Text(initials.isEmpty ? "@" : initials).font(.system(size: 9, weight: .semibold))
                        .frame(width: 20, height: 20).background(Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 5))
                    Text(item.label).font(mono)
                    Text(item.detail).font(.system(size: 12.5)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 0)
                case .word:
                    // Names never truncate; the description gives way.
                    (Text(String(item.label.prefix(item.typed))).foregroundColor(.accentColor)
                        + Text(String(item.label.dropFirst(item.typed)))
                        + Text(item.more > 0 ? "  › \(item.more) more" : "").font(.system(size: 11)).foregroundColor(.secondary))
                        .font(mono).lineLimit(1).fixedSize().frame(minWidth: 140, alignment: .leading)
                        .opacity(item.blocked ? 0.45 : 1)
                    Text(item.detail).font(.system(size: 12.5)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail).opacity(item.blocked ? 0.45 : 1)
                    Spacer(minLength: 0)
                    if let group = item.group { tag(group) }
                }
            }
            .padding(.horizontal, 8).frame(height: rowHeight)
            .background(index == selected ? Color.accentColor.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .help(item.command?.description ?? item.detail)
    }

    private func tag(_ group: String) -> some View {
        let color: Color = switch group {
        case "guest", "member": .green
        case "room": .teal
        case "role": .yellow
        case "admin": .red
        default: .gray
        }
        return Text(group).font(.system(size: 10.5)).foregroundStyle(color.opacity(0.9))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .overlay(Capsule().strokeBorder(color.opacity(0.7)))
    }

    /// The selected word's command, the words below it, or the line's command.
    private var usage: AnyView? {
        let item = state.items.indices.contains(selected) ? state.items[selected] : nil
        if let item, item.kind == .word, item.command == nil {
            let words = context.commands.filter { $0.name.hasPrefix(item.full + " ") }.map { String($0.name.dropFirst(item.full.count + 1)) }
            return AnyView((Text("/" + item.full).font(mono) + Text("  " + words.joined(separator: " | ")).font(mono).foregroundColor(.secondary)))
        }
        guard let command = item?.kind == .word ? item?.command : state.command else { return nil }
        let needs = CommandCompletion.needs(command, context: context, line: line)
        return AnyView(VStack(alignment: .leading, spacing: 5) {
            (Text("/" + command.name).font(mono) + Text(command.hint.map { " " + $0 } ?? "").font(mono).foregroundColor(.secondary))
            if state.items.isEmpty, let description = command.description {
                Text(description).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
            }
            if command.uses.contains("body.embeds"), !context.files.isEmpty {
                // The files this command will send, which the popover otherwise covers.
                HStack(spacing: 6) {
                    ForEach(Array(context.files.enumerated()), id: \.offset) { index, name in
                        HStack(spacing: 5) {
                            Image(systemName: "paperclip").font(.system(size: 10))
                            Text(name).lineLimit(1).truncationMode(.middle)
                            if let detach {
                                Button { detach(index) } label: { Image(systemName: "xmark.circle.fill") }
                                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Remove " + name)
                            }
                        }
                        .font(.system(size: 11.5)).padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.green.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                        .frame(maxWidth: 240, alignment: .leading)
                    }
                }
            }
            if !needs.filter({ !($0.field == "body.embeds" && $0.met) }).isEmpty {
                HStack(spacing: 6) {
                    ForEach(needs.filter { !($0.field == "body.embeds" && $0.met) }, id: \.field) { need in
                        if need.field == "body.embeds", !need.met, let attach {
                            // The one requirement the composer can meet from here.
                            Button(action: attach) {
                                Label("Attach a file…", systemImage: "paperclip").font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(Color.orange)
                                    .padding(.horizontal, 7).padding(.vertical, 2)
                                    .background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 5))
                            }.buttonStyle(.plain).help("Choose the file this command uses (Tab)")
                        } else {
                            Text((need.met ? "✓ " : "needs ") + need.label).font(.system(size: 11))
                                .foregroundStyle(need.met ? Color.secondary : Color.orange)
                                .padding(.horizontal, 7).padding(.vertical, 1)
                                .background((need.met ? Color.secondary : Color.orange).opacity(0.13), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                }
            }
        })
    }

    private var keys: some View {
        HStack(spacing: 14) {
            key("↑↓", "select")
            key("⇥", attach != nil && CommandCompletion.needsAttachment(state, context: context) ? "attach" : "complete")
            key("⇧⇥", "back"); key("↩", state.items.isEmpty ? "send" : "insert"); key("esc", "close")
            Spacer()
        }.font(.system(size: 11)).foregroundStyle(.tertiary)
    }

    private func key(_ symbol: String, _ label: String) -> some View {
        HStack(spacing: 4) {
            Text(symbol).font(.system(size: 10.5)).foregroundStyle(.secondary)
                .padding(.horizontal, 4).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 4))
            Text(label)
        }
    }
}
