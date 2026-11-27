import SwiftUI
import AppKit
import Markdown
import ApronCore

extension SwiftUI.Text {
    /// Isolate each separately supplied user string from surrounding UI text.
    init(userText: String) { self.init(verbatim: UserText.isolated(userText)) }
}

struct MarkdownImageReference: Hashable, Sendable {
    let source: String
    let index: Int
}

/// `ext:markdown` spoiler text: hidden until the reader reveals it.
struct SpoilerMark: Hashable, Sendable {
    let id: Int
    var revealed = false
}

enum SpoilerAttribute: AttributedStringKey {
    typealias Value = SpoilerMark
    static let name = "SideTableSpoiler"
}

/// `||text||` spoilers (`ext:markdown`). A run of exactly two bars opens or
/// closes as `~~` does: it opens before non-whitespace and closes after
/// non-whitespace, so `a || b` is no spoiler. Spoilers are inline and end
/// with their block. Code is never a spoiler.
enum Spoilers {
    /// Pairs delimiter positions in `characters`; `excluded` marks code.
    static func pairs(_ characters: [Character], excluded: (Int) -> Bool = { _ in false }) -> [(Int, Int)] {
        var openers: [Int] = []
        var result: [(Int, Int)] = []
        var index = 0
        while index < characters.count {
            guard characters[index] == "|", !excluded(index) else { index += 1; continue }
            var end = index
            while end < characters.count, characters[end] == "|", !excluded(end) { end += 1 }
            if end - index == 2 {
                let before = index > 0 ? characters[index - 1] : nil
                let after = end < characters.count ? characters[end] : nil
                let canOpen = after.map { !$0.isWhitespace } ?? false
                let canClose = before.map { !$0.isWhitespace } ?? false
                if canClose, let opener = openers.popLast() { result.append((opener, index)) }
                else if canOpen { openers.append(index) }
            }
            index = end
        }
        return result.sorted { $0.0 < $1.0 }
    }

    /// Removes the delimiters and marks each spoiler's text. `next` numbers
    /// spoilers across one message, so a reveal names one spoiler.
    static func mark(_ text: AttributedString, next: inout Int) -> AttributedString {
        let indices = Array(text.characters.indices)
        let characters = Array(text.characters)
        guard characters.contains("|") else { return text }
        var code: [Bool] = []
        for run in text.runs {
            code += repeatElement(run.inlinePresentationIntent?.contains(.code) == true, count: text[run.range].characters.count)
        }
        let found = pairs(characters) { $0 < code.count && code[$0] }.filter { $0.1 > $0.0 + 2 }
        guard !found.isEmpty else { return text }
        var result = text
        // Mark first, then remove delimiters from the end so earlier indices stay valid.
        var marks: [(Range<AttributedString.Index>, Int)] = []
        for (open, close) in found {
            marks.append((indices[open + 2]..<indices[close], next)); next += 1
        }
        for (range, id) in marks { result[range][SpoilerAttribute.self] = SpoilerMark(id: id) }
        for (open, close) in found.reversed() {
            result.removeSubrange(indices[close]..<text.characters.index(indices[close], offsetBy: 2))
            result.removeSubrange(indices[open]..<text.characters.index(indices[open], offsetBy: 2))
        }
        return result
    }

    /// Marks the given spoilers as revealed.
    static func revealing(_ ids: Set<Int>, in text: AttributedString) -> AttributedString {
        guard !ids.isEmpty else { return text }
        var result = text
        for run in text.runs {
            guard let mark = run[SpoilerAttribute.self], ids.contains(mark.id) else { continue }
            result[run.range][SpoilerAttribute.self] = SpoilerMark(id: mark.id, revealed: true)
        }
        return result
    }

    /// A message's text for one-line previews: Markdown spoilers become placeholders.
    static func preview(_ message: JSONObject?) -> String? {
        let body = message?.object("body") ?? [:]
        guard let text = body.string("text") else { return nil }
        return body.string("format") == "markdown" ? redacted(text) : text
    }

    /// Plain text with a placeholder for each spoiler, for places that show
    /// Markdown text without rendering it.
    static func redacted(_ text: String) -> String {
        let characters = Array(text)
        let found = pairs(characters).filter { $0.1 > $0.0 + 2 }
        guard !found.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for (open, close) in found {
            result += String(characters[cursor..<open]) + "[spoiler]"
            cursor = close + 2
        }
        return result + String(characters[cursor...])
    }
}

enum MarkdownImageAttribute: AttributedStringKey {
    typealias Value = MarkdownImageReference
    static let name = "SideTableMarkdownImage"
}

struct MessageBlock: Identifiable {
    enum Kind: Equatable { case paragraph, paragraphGroup, heading(Int), code(String), image(String), rule, table }
    let id: Int
    let kind: Kind
    var text: AttributedString
    var indent: Int = 0
    var quote: Bool = false
    var marker: String = ""
    var task: MarkdownTask?
    var table: MarkdownTable?
}

enum MarkdownCellAlignmentAttribute: AttributedStringKey {
    typealias Value = Int
    static let name = "SideTableMarkdownCellAlignment"
}

struct MarkdownTable {
    enum Alignment { case left, center, right }
    var alignments: [Alignment]
    var rows: [[AttributedString]]
}

struct MarkdownTask: Equatable {
    let checked: Bool
    let byteOffset: Int?

    init?(item: ListItem, bytes: [UInt8], starts: [Int]) {
        guard item.child(at: 0) is Paragraph else { return nil }
        guard let start = item.range?.lowerBound, start.line > 0, start.line <= starts.count else {
            return nil
        }
        let offset = starts[start.line - 1] + start.column - 1
        guard offset >= 0, offset < bytes.count else { return nil }
        let line = String(decoding: bytes[offset...].prefix { $0 != 10 && $0 != 13 }, as: UTF8.self)
        let regex = try! NSRegularExpression(pattern: #"^(?:[-+*]|[0-9]+[.)])[ \t]+\[([ xX])\](?=[ \t]|$)"#)
        guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else { return nil }
        checked = line[range] != " "
        byteOffset = offset + line[..<range.lowerBound].utf8.count
    }

    func toggled(in source: String) -> String? {
        var bytes = Array(source.utf8)
        guard let byteOffset, byteOffset > 0, byteOffset + 1 < bytes.count,
              bytes[byteOffset - 1] == 91, bytes[byteOffset + 1] == 93,
              checked ? [UInt8(120), 88].contains(bytes[byteOffset]) : bytes[byteOffset] == 32 else { return nil }
        bytes[byteOffset] = checked ? 32 : 120
        return String(bytes: bytes, encoding: .utf8)
    }
}

/// Paragraph geometry carried through the parsed-text cache into native rendering.
/// Headings, quote rules, code blocks and separators retain their own views.
struct MessageParagraphLayout: Hashable, Sendable {
    var indent: Int
    var marker: String
    var firstLine: Bool
    var gapBefore: Bool
    var markerRun: Bool = false
}

enum MessageParagraphAttribute: AttributedStringKey {
    typealias Value = MessageParagraphLayout
    static let name = "SideTableMessageParagraph"
}

extension MessageBlock {
    static func coalesced(_ blocks: [Self]) -> [Self] {
        var result: [Self] = []
        var pending: [Self] = []
        func flush() {
            guard pending.count > 1 else {
                result.append(contentsOf: pending); pending.removeAll(keepingCapacity: true); return
            }
            var text = AttributedString()
            for (index, block) in pending.enumerated() {
                if index > 0 { text += AttributedString("\n") }
                var remaining = block.text[block.text.startIndex..<block.text.endIndex]
                var firstLine = true
                repeat {
                    let end = remaining.characters.firstIndex(of: "\n")
                        .map { remaining.characters.index(after: $0) } ?? remaining.endIndex
                    var line = AttributedString(remaining[remaining.startIndex..<end])
                    let layout = MessageParagraphLayout(indent: block.indent, marker: block.marker,
                                                        firstLine: firstLine, gapBefore: firstLine && index > 0)
                    line[MessageParagraphAttribute.self] = layout
                    if firstLine && !block.marker.isEmpty {
                        var marker = AttributedString("\t" + block.marker + "\t")
                        var markerLayout = layout; markerLayout.markerRun = true
                        marker[MessageParagraphAttribute.self] = markerLayout
                        text += marker
                    }
                    text += line
                    remaining = remaining[end..<remaining.endIndex]
                    firstLine = false
                } while !remaining.characters.isEmpty
            }
            result.append(Self(id: pending[0].id, kind: .paragraphGroup, text: text))
            pending.removeAll(keepingCapacity: true)
        }
        for block in blocks {
            if block.kind == .paragraph && !block.quote && block.task == nil { pending.append(block) }
            else { flush(); result.append(block) }
        }
        flush()
        return result
    }
}

/// Presentation only: wire text and mention IDs remain unchanged.
enum MentionDisplay {
    private static let expression = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])@([A-Za-z0-9_](?:[A-Za-z0-9_.+@:-]*[A-Za-z0-9_])?)"#)

    static func text(_ source: String, names: [String: String]) -> String {
        String(attributed(source, names: names).characters)
    }

    static func attributed(_ source: String, names: [String: String]) -> AttributedString {
        var result = AttributedString()
        var cursor = source.startIndex
        for match in expression.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let idRange = Range(match.range(at: 1), in: source),
                  let name = names[String(source[idRange])], !name.isEmpty,
                  let range = Range(match.range, in: source) else { continue }
            result += AttributedString(String(source[cursor..<range.lowerBound]))
            var mention = AttributedString("@" + name)
            var destination = URLComponents()
            destination.scheme = "sidetable-mention"; destination.host = "user"
            destination.queryItems = [URLQueryItem(name: "id", value: String(source[idRange]))]
            mention.link = destination.url
            result += mention
            cursor = range.upperBound
        }
        result += AttributedString(String(source[cursor...]))
        return result
    }

    static func userID(_ url: URL, names: [String: String]) -> String? {
        guard url.scheme == "sidetable-mention", url.host == "user",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let id = parts.queryItems?.first(where: { $0.name == "id" })?.value,
              names[id] != nil else { return nil }
        return id
    }

}

/// Room and thread references follow protocol Appendix A.3; titles are literal text.
enum RoomReferenceDisplay {
    static func isReference(_ url: URL?) -> Bool {
        url?.scheme == "apron" && url?.host == nil && url?.query?.hasPrefix("room=") == true
    }
    private static let expression = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])#([A-Za-z0-9_](?:[A-Za-z0-9_.+@:-]*[A-Za-z0-9_])?)"#)
    static func ids(in source: String) -> Set<String> {
        Set(expression.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap {
            Range($0.range(at: 1), in: source).map { String(source[$0]) }
        })
    }
    static func attributed(_ source: String, names: [String: String], rooms: [String: String]) -> AttributedString {
        var result = AttributedString()
        var cursor = source.startIndex
        for match in expression.matches(in: source, range: NSRange(source.startIndex..., in: source)) {
            guard let idRange = Range(match.range(at: 1), in: source),
                  let title = rooms[String(source[idRange])],
                  let range = Range(match.range, in: source) else { continue }
            result += MentionDisplay.attributed(String(source[cursor..<range.lowerBound]), names: names)
            let id = String(source[idRange])
            var reference = AttributedString("#" + (title.isEmpty ? id : title))
            reference.link = URL(string: "apron:?room=" + ApronLink.encode(id))
            result += reference
            cursor = range.upperBound
        }
        result += MentionDisplay.attributed(String(source[cursor...]), names: names)
        return result
    }
}

/// Detect web links before mentions so URL paths and query strings remain intact.
enum MessageTextDisplay {
    private static let detector = try! NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    /// Bare `apron:?` links (`ext:markdown`), without trailing punctuation.
    private static let apronLink = try! NSRegularExpression(pattern: #"(?<![\p{L}\p{N}])apron:\?[^\s<>"`]+"#, options: .caseInsensitive)

    static func links(in source: String) -> [(Range<String.Index>, URL)] {
        let whole = NSRange(source.startIndex..., in: source)
        var found: [(Range<String.Index>, URL)] = detector.matches(in: source, range: whole).compactMap { match in
            guard let url = match.url, ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  MediaPolicy.safeLink(url), let range = Range(match.range, in: source) else { return nil }
            return (range, url)
        }
        for match in apronLink.matches(in: source, range: whole) {
            guard var range = Range(match.range, in: source) else { continue }
            while range.upperBound > range.lowerBound, let last = source[range].last, ".,;:!?)]}'".contains(last) {
                range = range.lowerBound..<source.index(before: range.upperBound)
            }
            // Room-only links resolve against the message's server when opened, so
            // validate them against a stand-in server; unsafe links stay text.
            guard let url = URL(string: String(source[range])),
                  MessageNavigation.destination(url, relativeTo: "wss://server.invalid/") == .review,
                  !found.contains(where: { $0.0.overlaps(range) }) else { continue }
            found.append((range, url))
        }
        return found.sorted { $0.0.lowerBound < $1.0.lowerBound }
    }

    static func attributed(_ source: String, names: [String: String] = [:], roomNames: [String: String] = [:]) -> AttributedString {
        var result = AttributedString()
        var cursor = source.startIndex
        for (range, url) in links(in: source) {
            result += RoomReferenceDisplay.attributed(String(source[cursor..<range.lowerBound]), names: names, rooms: roomNames)
            var link = AttributedString(String(source[range]))
            link.link = url
            result += link
            cursor = range.upperBound
        }
        result += RoomReferenceDisplay.attributed(String(source[cursor...]), names: names, rooms: roomNames)
        return result
    }
}

struct MessageMarkdown {
    static let maximumBytes = 64 * 1024
    static let maximumDepth = 32
    let blocks: [MessageBlock]
    let displayBlocks: [MessageBlock]
    let usedFallback: Bool

    init(_ source: String, endpoint: String? = nil, mentionNames: [String: String] = [:], roomNames: [String: String] = [:]) {
        func fallback() -> [MessageBlock] {
            // Characters may contain arbitrarily many combining scalars. Bound
            // UTF-8 bytes instead, stopping only at a complete scalar boundary.
            var text = ""
            var bytes = 0
            for scalar in source.unicodeScalars {
                let size = scalar.utf8.count
                guard bytes + size <= Self.maximumBytes else { break }
                text.unicodeScalars.append(scalar)
                bytes += size
            }
            if source.utf8.count > bytes {
                text += "\n[Message truncated for display. Use Copy Text for the full source.]"
            }
            return [MessageBlock(id: 0, kind: .paragraph, text: AttributedString(text))]
        }
        guard source.utf8.count <= Self.maximumBytes else { blocks = fallback(); displayBlocks = blocks; usedFallback = true; return }
        let document = Markdown.Document(parsing: source, options: [.disableSmartOpts])
        var stack: [(any Markup, Int)] = [(document, 0)]
        var count = 0
        while let (node, depth) = stack.popLast() {
            count += 1
            guard depth <= Self.maximumDepth, count <= 4096 else { blocks = fallback(); displayBlocks = blocks; usedFallback = true; return }
            stack.append(contentsOf: node.children.map { ($0, depth + 1) })
        }
        let sourceBytes = Array(source.utf8)
        var lineStarts = [0]
        for (index, byte) in sourceBytes.enumerated() {
            if byte == 10 || (byte == 13 && (index + 1 == sourceBytes.count || sourceBytes[index + 1] != 10)) { lineStarts.append(index + 1) }
        }
        var result: [MessageBlock] = []
        var imageIndex = 0
        var spoilerIndex = 0
        func inline(_ node: any Markup, mentions: Bool = true) -> AttributedString {
            if let text = node as? Markdown.Text { return mentions ? MessageTextDisplay.attributed(text.string, names: mentionNames, roomNames: roomNames) : AttributedString(text.string) }
            if let code = node as? InlineCode {
                var text = AttributedString(code.code); text.inlinePresentationIntent = .code; return text
            }
            if node is SoftBreak { return AttributedString("\n") }
            if node is LineBreak { return AttributedString("\n") }
            if let html = node as? InlineHTML { return AttributedString(html.rawHTML) }
            var text = node.children.reduce(into: AttributedString()) { $0 += inline($1, mentions: mentions && !(node is Markdown.Link) && !(node is Markdown.Image)) }
            if node is Strong || node is Emphasis {
                for run in text.runs {
                    text[run.range].inlinePresentationIntent = (run.inlinePresentationIntent ?? []).union(node is Strong ? .stronglyEmphasized : .emphasized)
                }
            }
            if node is Strikethrough { text.strikethroughStyle = .single }
            if let link = node as? Markdown.Link, let destination = link.destination,
               let url = URL(string: destination), MessageNavigation.destination(url, relativeTo: endpoint) != .blocked { text.link = url }
            if let image = node as? Markdown.Image {
                // One run keeps even formatted alt text and empty descriptions together.
                let alt = String(text.characters)
                text = AttributedString(alt.isEmpty ? "Image" : alt)
                text[MarkdownImageAttribute.self] = MarkdownImageReference(source: image.source ?? "", index: imageIndex)
                imageIndex += 1
            }
            return text
        }
        func visit(_ node: any Markup, indent: Int = 0, quote: Bool = false, marker: String = "") {
            func append(_ kind: MessageBlock.Kind, _ text: AttributedString) {
                result.append(MessageBlock(id: result.count, kind: kind, text: text, indent: indent, quote: quote, marker: marker))
            }
            func appendRich(_ kind: MessageBlock.Kind) {
                let text = Spoilers.mark(inline(node), next: &spoilerIndex)
                var pending = AttributedString()
                var first = true
                func emit(_ kind: MessageBlock.Kind, _ value: AttributedString) {
                    result.append(MessageBlock(id: result.count, kind: kind, text: value, indent: indent,
                                               quote: quote, marker: first ? marker : ""))
                    first = false
                }
                func flush() {
                    if !pending.characters.isEmpty { emit(kind, pending); pending = AttributedString() }
                }
                for run in text.runs {
                    if let source = run[MarkdownImageAttribute.self] {
                        flush()
                        emit(.image(source.source), AttributedString(String(text[run.range].characters)))
                    } else { pending += AttributedString(text[run.range]) }
                }
                flush()
            }
            switch node {
            case let code as CodeBlock: append(.code(code.language ?? ""), AttributedString(code.code))
            case let heading as Heading: appendRich(.heading(heading.level))
            case is Paragraph: appendRich(.paragraph)
            case is ThematicBreak: append(.rule, AttributedString())
            case let html as HTMLBlock: append(.paragraph, AttributedString(html.rawHTML))
            case is BlockQuote:
                for child in node.children { visit(child, indent: indent, quote: true) }
            case let table as Markdown.Table:
                let rows = [table.head.children.map { Spoilers.mark(inline($0), next: &spoilerIndex) }]
                    + table.body.children.map { row in row.children.map { Spoilers.mark(inline($0), next: &spoilerIndex) } }
                let alignments: [MarkdownTable.Alignment] = table.columnAlignments.map {
                    switch $0 { case .center: return .center; case .right: return .right; default: return .left }
                }
                result.append(MessageBlock(id: result.count, kind: .table, text: AttributedString(), indent: indent,
                                           quote: quote, marker: marker, table: MarkdownTable(alignments: alignments, rows: rows)))
            case is UnorderedList, is OrderedList:
                let start = (node as? OrderedList).map { Int($0.startIndex) }
                for (offset, item) in node.children.enumerated() {
                    let task = (item as? ListItem).flatMap { MarkdownTask(item: $0, bytes: sourceBytes, starts: lineStarts) }
                    let label = start.map { "\($0 + offset)." } ?? "•"
                    for (index, child) in item.children.enumerated() {
                        let first = result.count
                        visit(child, indent: indent + 1, quote: quote, marker: index == 0 && task == nil ? label : "")
                        if index == 0, let task {
                            if result.count == first { append(.paragraph, AttributedString()) }
                            // cmark's task extension misses markers inside some quoted lists.
                            if (item as? ListItem)?.checkbox == nil {
                                var content = result[first].text
                                if String(content.characters).hasPrefix(task.checked ? "[x]" : "[ ]") || String(content.characters).hasPrefix("[X]") {
                                    let end = content.characters.index(content.startIndex, offsetBy: 3)
                                    content.removeSubrange(content.startIndex..<end)
                                    while let first = content.characters.first, first == " " || first == "\t" {
                                        content.removeSubrange(content.startIndex..<content.characters.index(after: content.startIndex))
                                    }
                                    result[first].text = content
                                }
                            }
                            result[first].task = task
                        }
                    }
                }
            case is Markdown.Document, is ListItem:
                for child in node.children { visit(child, indent: indent, quote: quote, marker: marker) }
            default: append(.paragraph, AttributedString(node.format()))
            }
        }
        visit(document)
        blocks = result; displayBlocks = MessageBlock.coalesced(result); usedFallback = false
    }
}

/// Rows are rebuilt as the reader scrolls; parsing synchronously from a cache keeps
/// a rebuilt row at its final layout in its first frame.
@MainActor final class MessageMarkdownCache {
    static let shared = MessageMarkdownCache()
    private struct Key: Hashable { let source: String; let endpoint: String?; let mentionNames: [String: String]; let roomNames: [String: String] }
    private struct Entry { let value: MessageMarkdown; let cost: Int; var lastUse: UInt64 }
    private var entries: [Key: Entry] = [:]
    /// Least recently used entries are evicted first, so rows on screen stay parsed.
    private var clock: UInt64 = 0
    let limit: Int
    let byteLimit: Int
    private(set) var retainedBytes = 0
    var entryCount: Int { entries.count }

    init(limit: Int = 1000, byteLimit: Int = 8 * 1024 * 1024) {
        self.limit = max(0, limit); self.byteLimit = max(0, byteLimit)
    }

    func parsed(_ source: String, endpoint: String?, mentionNames: [String: String], roomNames: [String: String] = [:]) -> MessageMarkdown {
        let key = Key(source: source, endpoint: endpoint, mentionNames: mentionNames, roomNames: roomNames)
        clock &+= 1
        if let parsed = entries[key] {
            entries[key]?.lastUse = clock
            return parsed.value
        }
        let parsed = MessageMarkdown(source, endpoint: endpoint, mentionNames: mentionNames, roomNames: roomNames)
        // Never retain an oversized original just to cache its bounded fallback.
        guard limit > 0, source.utf8.count <= MessageMarkdown.maximumBytes else { return parsed }
        // Account for retained text plus conservative container/run overhead.
        // Shared string storage may make the actual cost smaller than this estimate.
        let cost = source.utf8.count + (endpoint?.utf8.count ?? 0) + 256
            + roomNames.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 128 }
            + mentionNames.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count + 128 }
            + (parsed.blocks + parsed.displayBlocks).reduce(0) { $0 + String($1.text.characters).utf8.count + $1.text.runs.count * 256 + $1.imageSourceBytes + $1.tableBytes + 128 }
        guard cost <= byteLimit else { return parsed }
        // A linear scan is cheap beside the parse that precedes every insertion.
        while entries.count >= limit || retainedBytes + cost > byteLimit,
              let oldest = entries.min(by: { $0.value.lastUse < $1.value.lastUse })?.key {
            if let removed = entries.removeValue(forKey: oldest) { retainedBytes -= removed.cost }
        }
        entries[key] = Entry(value: parsed, cost: cost, lastUse: clock)
        retainedBytes += cost
        return parsed
    }

    func contains(_ source: String, endpoint: String?, mentionNames: [String: String], roomNames: [String: String] = [:]) -> Bool {
        entries[Key(source: source, endpoint: endpoint, mentionNames: mentionNames, roomNames: roomNames)] != nil
    }

    func clear() {
        entries.removeAll(); retainedBytes = 0
    }
}

struct MarkdownMessageView: View {
    let source: String
    let size: Double
    var mentionNames: [String: String] = [:]
    var roomNames: [String: String] = [:]
    var endpoint: String? = nil
    var reviewLink: ((URL) -> Void)? = nil
    var showMention: ((String) -> Void)? = nil
    var emojiStore: CustomEmojiStore? = nil
    // Kept injectable for before/after rendering benchmarks.
    var mergeParagraphs = true
    var toggleTask: ((MarkdownTask) -> Void)? = nil
    var body: some View {
        let _ = RenderProfile.count("markdownBody")
        let parsed = MessageMarkdownCache.shared.parsed(source, endpoint: endpoint, mentionNames: mentionNames, roomNames: roomNames)
        VStack(alignment: .leading, spacing: 8) {
            ForEach(mergeParagraphs ? parsed.displayBlocks : parsed.blocks) { block in
                HStack(alignment: .top, spacing: 7) {
                    if block.quote { Rectangle().fill(.secondary.opacity(0.4)).frame(width: 3) }
                    if let task = block.task {
                        Button { toggleTask?(task) } label: {
                            Image(systemName: task.checked ? "checkmark.square" : "square")
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary)
                        .disabled(toggleTask == nil || task.byteOffset == nil)
                        .accessibilityLabel("Task: " + String(block.text.characters))
                        .accessibilityValue(task.checked ? "Checked" : "Unchecked")
                        .help(toggleTask == nil ? "Only people allowed to edit this message can change tasks" : "Toggle task")
                    }
                    if !block.marker.isEmpty { Text(userText: block.marker).foregroundStyle(.secondary).frame(minWidth: 18, alignment: .trailing) }
                    content(block).frame(maxWidth: .infinity, alignment: .leading)
                }.fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, CGFloat(max(0, block.indent - 1)) * 16)
            }
        }
        .font(.system(size: size))
        .environment(\.openURL, OpenURLAction { url in
            if let id = MentionDisplay.userID(url, names: mentionNames), let showMention {
                showMention(id)
                return .handled
            }
            return MessageNavigation.open(url, relativeTo: endpoint, review: reviewLink)
        })
    }
    private func cellParts(_ text: AttributedString) -> [MessageBlock] {
        var parts: [MessageBlock] = []
        var pending = AttributedString()
        for run in text.runs {
            if let image = run[MarkdownImageAttribute.self] {
                if !pending.characters.isEmpty {
                    parts.append(MessageBlock(id: parts.count, kind: .paragraph, text: pending)); pending = AttributedString()
                }
                parts.append(MessageBlock(id: parts.count, kind: .image(image.source), text: AttributedString(text[run.range])))
            } else { pending += AttributedString(text[run.range]) }
        }
        if !pending.characters.isEmpty { parts.append(MessageBlock(id: parts.count, kind: .paragraph, text: pending)) }
        return parts
    }
    private func tableCell(_ text: AttributedString, header: Bool, alignment: MarkdownTable.Alignment) -> some View {
        var aligned = text
        aligned[MarkdownCellAlignmentAttribute.self] = alignment == .right ? NSTextAlignment.right.rawValue : alignment == .center ? NSTextAlignment.center.rawValue : NSTextAlignment.left.rawValue
        return
        VStack(alignment: .leading, spacing: 4) {
            ForEach(cellParts(aligned)) { part in
                if case .image(let source) = part.kind {
                    RemoteImageCard(source: source, alt: String(part.text.characters), endpoint: endpoint)
                } else {
                    EmojiMessageText(text: part.text, size: size, semibold: header, store: emojiStore)
                }
            }
        }
    }
    @ViewBuilder private func content(_ block: MessageBlock) -> some View {
        switch block.kind {
        case .table:
            if let table = block.table {
                ScrollView(.horizontal) {
                    Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                        ForEach(table.rows.indices, id: \.self) { row in
                            GridRow {
                                ForEach(table.rows[row].indices, id: \.self) { column in
                                    let alignment = table.alignments.indices.contains(column) ? table.alignments[column] : .left
                                    tableCell(table.rows[row][column], header: row == 0, alignment: alignment)
                                        .frame(minWidth: 60, maxWidth: 280, alignment: alignment == .right ? .trailing : alignment == .center ? .center : .leading)
                                        .padding(8)
                                        .frame(maxHeight: .infinity, alignment: .topLeading)
                                        .background(row == 0 ? Color.secondary.opacity(0.15) : Color.secondary.opacity(row.isMultiple(of: 2) ? 0.06 : 0.02))
                                        .overlay(Rectangle().stroke(.separator, lineWidth: 0.5))
                                        .gridColumnAlignment(alignment == .right ? .trailing : alignment == .center ? .center : .leading)
                                }
                            }
                        }
                    }.padding(1)
                }.accessibilityLabel("Table")
            }
        case .rule: Rectangle().fill(.separator).frame(height: 1).padding(.vertical, 4)
        case .code(let language):
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(userText: language.isEmpty ? "Code" : language).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Copy Code") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(String(block.text.characters), forType: .string)
                    }.font(.caption).buttonStyle(.borderless).accessibilityLabel("Copy code block")
                }
                let codeSize = MessageTextStyle.codeBlockSize(for: size)
                CodeBlockText(text: block.text, size: codeSize)
                    .frame(maxWidth: .infinity)
                    .frame(height: MessageTextStyle.codeBlockHeight(String(block.text.characters), size: codeSize))
            }.padding(10).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 7))
        case .image(let source):
            RemoteImageCard(source: source, alt: String(block.text.characters), endpoint: endpoint)
                .id(source)
        case .heading(let level):
            EmojiMessageText(text: block.text, size: size + Double(max(1, 7 - level)), semibold: true, lineSpacing: 0, store: emojiStore)
                .accessibilityAddTraits(.isHeader)
        case .paragraph, .paragraphGroup: EmojiMessageText(text: block.text, size: size, store: emojiStore).fixedSize(horizontal: false, vertical: true)
        }
    }
}


private extension MessageBlock {
    var tableBytes: Int {
        guard let table else { return 0 }
        var bytes = 0
        for row in table.rows {
            for cell in row {
                bytes += String(cell.characters).utf8.count
                bytes += cell.runs.count * 256 + 128
                for run in cell.runs { bytes += run[MarkdownImageAttribute.self]?.source.utf8.count ?? 0 }
            }
        }
        return bytes
    }
    var imageSourceBytes: Int {
        if case .image(let source) = kind { return source.utf8.count }
        return 0
    }
}

/// Markdown image URLs are sender-controlled. Loading requires a click or trusted host;
/// no cookies, credentials, disk cache, or redirects accompany that request.
enum MarkdownImageLoader {
    static let maximumBytes = 8 * 1024 * 1024

    static func url(_ source: String, endpoint: String?) -> URL? {
        guard !source.isEmpty else { return nil }
        var base = endpoint.flatMap { URLComponents(string: $0) }
        if base?.scheme == "wss" { base?.scheme = "https" }
        if base?.scheme == "ws" { base?.scheme = "http" }
        guard let url = URL(string: source, relativeTo: base?.url)?.absoluteURL,
              MediaPolicy.safeLink(url), let host = url.host, !host.isEmpty else { return nil }
        return url
    }

    @concurrent static func load(_ url: URL) async throws -> CGImage {
        guard Self.url(url.absoluteString, endpoint: nil) != nil else { throw URLError(.unsupportedURL) }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 30
        let session = URLSession(configuration: configuration, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url)
        request.setValue("image/*", forHTTPHeaderField: "Accept")
        let (data, _) = try await BoundedDownload.data(for: request, session: session, limit: maximumBytes) { response in
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  response.expectedContentLength <= maximumBytes else { throw URLError(.badServerResponse) }
        }
        try Task.checkCancellation()
        guard let image = MediaCache.downsample(data) else { throw URLError(.cannotDecodeContentData) }
        return image
    }
}

/// Explicit or trusted loading shared by Markdown images and external OG thumbnails.
struct RemoteImageCard: View {
    let source: String
    let alt: String
    let endpoint: String?
    var embedded = false
    var destination: URL? = nil
    @State private var image: NSImage?
    @AppStorage(TrustedMediaDomains.defaultsKey) private var trustedDomains = ""
    @State private var request = 0
    @State private var loading = false
    @State private var loadID = UUID()
    @State private var error: String?
    private var url: URL? { MarkdownImageLoader.url(source, endpoint: endpoint) }
    private var trusted: Bool { url.map { TrustedMediaDomains.allows($0, saved: trustedDomains) } ?? false }
    private struct LoadRequest: Equatable { let url: URL?; let trusted: Bool; let attempt: Int }

    private func picture(_ image: NSImage) -> some View {
        Image(nsImage: image).resizable().scaledToFit()
            .frame(maxWidth: 420, maxHeight: embedded ? 315 : 300, alignment: embedded ? .center : .leading)
            .accessibilityLabel(alt)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let image {
                if let destination, MediaPolicy.safeLink(destination) {
                    Link(destination: destination) { picture(image) }.buttonStyle(.plain)
                } else { picture(image) }
            }
            if !embedded || image == nil {
                VStack(alignment: .leading, spacing: 8) {
                    if !embedded { Text(userText: alt).font(.callout.weight(.medium)) }
                    if let url {
                        if embedded {
                            Text(userText: "Image from " + (url.host ?? url.absoluteString))
                                .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Link(destination: url) { Text(userText: url.absoluteString).lineLimit(3) }
                                .font(.caption)
                        }
                        if image == nil {
                            HStack {
                                Button("Load image") { request += 1 }.disabled(loading)
                                if loading { ProgressView().controlSize(.small) }
                            }
                        }
                        if !trusted, let host = url.host.flatMap(TrustedMediaDomains.normalize) {
                            Button { trustedDomains = TrustedMediaDomains.adding(host, to: trustedDomains) } label: {
                                Text(userText: "Always load from " + host)
                            }
                        }
                    } else {
                        Text(userText: source).font(.caption).lineLimit(3)
                        Text("Image address unavailable").font(.caption).foregroundStyle(.secondary)
                    }
                    if let error { Text(userText: error).font(.caption).foregroundStyle(.secondary) }
                }.padding(embedded ? 12 : 0)
            }
        }.padding(embedded ? 0 : 12).frame(maxWidth: 420, alignment: .leading)
            .background { if !embedded { RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.3)) } }
            .task(id: LoadRequest(url: url, trusted: trusted, attempt: request)) {
                guard image == nil, trusted || request > 0, let url else { return }
                let operation = UUID()
                loadID = operation; loading = true; error = nil
                defer { if loadID == operation { loading = false } }
                do {
                    let decoded = try await MarkdownImageLoader.load(url)
                    try Task.checkCancellation()
                    image = NSImage(cgImage: decoded, size: .zero)
                } catch {
                    if !Task.isCancelled, loadID == operation { self.error = "Could not load image. Try again or open its link." }
                }
            }
    }
}
