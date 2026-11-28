import Foundation
import ApronCore

struct ComposerSuggestion: Identifiable, Equatable {
    let insertion: String
    let label: String
    let search: String
    var id: String { insertion }
}

/// One entry of an `ext:command_list` result: a command that the user can use.
struct ServerCommand: Equatable, Sendable {
    let name: String
    var description: String?
    var hint: String?
    var uses: [String] = []
    var requires: [String] = []
    var group: String?

    /// Commands in the server's order. Entries with an invalid or repeated name
    /// are skipped; fields of the wrong type take their defaults.
    static func list(_ result: JSONObject) -> [ServerCommand] {
        var seen = Set<String>()
        return Array(result.objects("commands").compactMap { entry -> ServerCommand? in
            guard let name = entry.string("name"), valid(name), seen.insert(name).inserted else { return nil }
            func text(_ key: String) -> String? {
                entry.string(key).map { $0.components(separatedBy: .newlines).joined(separator: " ").trimmingCharacters(in: .whitespaces) }
                    .flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
            }
            let uses = entry.strings("uses")
            return ServerCommand(name: name, description: text("description"), hint: text("hint"),
                                 uses: uses, requires: entry.strings("requires").filter(uses.contains), group: text("group"))
        }.prefix(500))
    }

    /// Words of non-whitespace separated by single spaces.
    static func valid(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 128 && name.split(separator: " ", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.contains(where: { $0.isWhitespace || $0.isNewline })
        }
    }

}

/// What the composer knows for command completion: the server's commands
/// for this account, and the draft's reply and attachments.
struct CommandContext: Equatable {
    var commands: [ServerCommand] = []
    var replying = false
    /// Names of the files staged with the draft.
    var files: [String] = []
    var attachments: Bool { !files.isEmpty }
}

/// Shell-like completion of a message's first line when it starts with `/`.
/// Each level lists the next word of the command names under the typed words,
/// such as `add` and `remove` under `/emoji`. After a whole command, members
/// are offered when the command uses `body.mentions`. Hints are shown as
/// written and never parsed (`ext:command_list`).
enum CommandCompletion {
    struct Item: Equatable, Identifiable {
        enum Kind: Equatable { case word, member }
        let kind: Kind
        /// The word, or `@id` for a member.
        let label: String
        /// The command name up to this word, or the member's `@id`.
        let full: String
        /// The command's description, the words below it, or the member's name.
        let detail: String
        /// Characters of `label` already typed.
        let typed: Int
        /// Commands below this word.
        var more = 0
        var group: String?
        var command: ServerCommand?
        /// A requirement that the draft cannot meet now, such as a reply.
        var blocked = false
        var id: String { (kind == .word ? "w:" : "m:") + full }
    }

    struct State: Equatable {
        /// Typed words above this level.
        let crumbs: [String]
        let items: [Item]
        /// Members of a whole command, rather than command words.
        let arguments: Bool
        /// The whole command that the line names, if any.
        let command: ServerCommand?
        /// Hint shown after the caret while no argument is typed.
        let ghost: String?
        /// Groups head the first level only.
        var grouped: Bool { crumbs.isEmpty && !arguments }
    }

    static let groupOrder = ["all", "guest", "member", "room", "role", "admin"]

    /// The completion for `line`, the text before the caret, or nil when the
    /// line is not a command: not `/`, `//`, or more than one line.
    static func state(line: String, context: CommandContext, members: [ComposerSuggestion]) -> State? {
        guard line.hasPrefix("/"), !line.hasPrefix("//"), !line.contains(where: \.isNewline), !context.commands.isEmpty else { return nil }
        let body = String(line.dropFirst())
        let commands = context.commands
        let command = commands.filter { body == $0.name || body.hasPrefix($0.name + " ") }.max { $0.name.count < $1.name.count }
        let rest = command.map { String(body.dropFirst($0.name.count)) } ?? ""
        let ghost = command.flatMap { command in
            command.hint.flatMap { rest.trimmingCharacters(in: .whitespaces).isEmpty ? (rest.hasSuffix(" ") ? "" : " ") + $0 : nil }
        }
        if let command, rest.hasPrefix(" "), !commands.contains(where: { $0.name != command.name && $0.name.hasPrefix(body) }) {
            guard command.uses.contains("body.mentions") else {
                return State(crumbs: command.name.split(separator: " ").map(String.init), items: [], arguments: true, command: command, ghost: ghost)
            }
            let token = String(rest.split(separator: " ", omittingEmptySubsequences: false).last ?? "")
            // Offer members until one is mentioned, then only for a word that starts with @.
            guard token.hasPrefix("@") || !rest.dropLast(token.count).contains("@") else {
                return State(crumbs: command.name.split(separator: " ").map(String.init), items: [], arguments: true, command: command, ghost: ghost)
            }
            let query = token.hasPrefix("@") ? String(token.dropFirst()) : token
            let people = members.filter { $0.insertion.hasPrefix("@") }.compactMap { member -> Item? in
                let id = String(member.insertion.dropFirst())
                let name = member.label.components(separatedBy: " · @").first ?? id
                guard query.isEmpty || id.localizedCaseInsensitiveContains(query) || name.localizedCaseInsensitiveContains(query) else { return nil }
                return Item(kind: .member, label: member.insertion, full: member.insertion, detail: name, typed: 0)
            }
            return State(crumbs: command.name.split(separator: " ").map(String.init), items: Array(people.prefix(50)),
                         arguments: true, command: command, ghost: ghost)
        }
        var words = body.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        let named = Dictionary(commands.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let partial = words.removeLast()
        let base = words.joined(separator: " ")
        var items: [Item] = []
        for candidate in commands {
            guard base.isEmpty || candidate.name == base || candidate.name.hasPrefix(base + " ") else { continue }
            let tail = base.isEmpty ? candidate.name : String(candidate.name.dropFirst(base.count + 1))
            guard let word = tail.split(separator: " ").first.map(String.init),
                  word.lowercased().hasPrefix(partial.lowercased()) else { continue }
            let full = base.isEmpty ? word : base + " " + word
            if let index = items.firstIndex(where: { $0.full == full }) {
                if candidate.name != full { items[index].more += 1 }
                continue
            }
            let exact = named[full]
            let children = commands.filter { $0.name.hasPrefix(full + " ") }.map { String($0.name.dropFirst(full.count + 1)) }
            var item = Item(kind: .word, label: word, full: full,
                            detail: exact?.description ?? children.joined(separator: ", "), typed: partial.count,
                            more: candidate.name == full ? 0 : 1, group: exact?.group ?? candidate.group, command: exact)
            item.blocked = exact.map { blocked($0, context: context) } ?? false
            items.append(item)
        }
        let rank = { (item: Item) in groupOrder.firstIndex(of: item.group ?? "") ?? groupOrder.count }
        items = items.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        return State(crumbs: words, items: items, arguments: false, command: command, ghost: ghost)
    }

    static func blocked(_ command: ServerCommand, context: CommandContext) -> Bool {
        (command.requires.contains("reply_to") && !context.replying) || (command.requires.contains("body.embeds") && !context.attachments)
    }

    /// Requirements to show as chips, other than the room.
    static func needs(_ command: ServerCommand, context: CommandContext, line: String) -> [(field: String, label: String, met: Bool)] {
        command.requires.compactMap { field in
            switch field {
            case "reply_to": (field, "a reply", context.replying)
            case "body.embeds": (field, "an attachment", context.attachments)
            case "body.mentions": (field, "a mention", line.contains("@"))
            default: nil
            }
        }
    }

    /// The line names a whole command that still needs an attachment, so Tab
    /// and the usage strip offer to attach one.
    static func needsAttachment(_ state: State, context: CommandContext) -> Bool {
        state.items.isEmpty && !context.attachments && state.command?.requires.contains("body.embeds") == true
    }

    /// Tab: complete the prefix that every listed word shares, or else take
    /// the selected item and descend a level.
    static func tab(line: String, state: State, selected: Int) -> String? {
        let words = state.items.filter { $0.kind == .word }.map(\.label)
        if words.count > 1 {
            let partial = String(line.dropFirst()).split(separator: " ", omittingEmptySubsequences: false).last.map(String.init) ?? ""
            let common = words.dropFirst().reduce(words[0]) { prefix, word in String(prefix.commonPrefix(with: word)) }
            if common.count > partial.count { return String(line.dropLast(partial.count)) + common }
        }
        return accept(line: line, item: state.items.indices.contains(selected) ? state.items[selected] : nil)
    }

    /// Return or a click: put the item on the line, followed by a space.
    static func accept(line: String, item: Item?) -> String? {
        guard let item else { return nil }
        switch item.kind {
        case .word: return "/" + item.full + " "
        case .member:
            let token = line.split(separator: " ", omittingEmptySubsequences: false).last ?? ""
            return String(line.dropLast(token.count)) + item.full + " "
        }
    }

    /// Shift-Tab: drop the last word, up one level.
    static func back(line: String) -> String {
        var words = String(line.dropFirst()).trimmingCharacters(in: .whitespaces).split(separator: " ").map(String.init)
        if !words.isEmpty { words.removeLast() }
        return "/" + words.joined(separator: " ") + (words.isEmpty ? "" : " ")
    }
}

struct ComposerInsertion: Equatable {
    let id = UUID()
    let text: String
    var focus = true
}

struct EmojiEntry: Decodable, Identifiable, Sendable {
    let emoji: String
    let description: String
    let aliases: [String]
    let tags: [String]
    var id: String { emoji }
    let search: String

    private enum CodingKeys: String, CodingKey { case emoji, description, aliases, tags }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        emoji = try values.decode(String.self, forKey: .emoji)
        description = try values.decode(String.self, forKey: .description)
        aliases = try values.decode([String].self, forKey: .aliases)
        tags = try values.decode([String].self, forKey: .tags)
        search = ([description] + aliases + tags).joined(separator: " ")
    }
}

enum EmojiCatalog {
    static let entries: [EmojiEntry] = {
        guard let url = Bundle.main.url(forResource: "emoji", withExtension: "json"),
              let data = try? Data(contentsOf: url), let entries = try? JSONDecoder().decode([EmojiEntry].self, from: data) else { return [] }
        var seen = Set<String>()
        return entries.filter { !$0.emoji.isEmpty && seen.insert($0.emoji).inserted }
    }()
    /// Entries are unique by emoji, as filtered above.
    static let byEmoji = Dictionary(uniqueKeysWithValues: entries.map { ($0.emoji, $0) })
    static func matching(_ query: String) -> [EmojiEntry] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? entries : entries.filter { $0.search.localizedCaseInsensitiveContains(query) || $0.emoji == query }
    }
}

struct RecentEmojis {
    var defaults: UserDefaults = .standard
    private let key = "recentEmojis"
    private let fallback = ["👍", "❤️", "🎉", "👀", "✨", "😀", "🚀"]

    var entries: [EmojiEntry] {
        let catalog = EmojiCatalog.byEmoji
        var seen = Set<String>()
        return Array(((defaults.stringArray(forKey: key) ?? []) + fallback)
            .filter { seen.insert($0).inserted }
            .compactMap { catalog[$0] }.prefix(7))
    }

    func record(_ emoji: String) {
        guard EmojiCatalog.byEmoji[emoji] != nil else { return }
        let previous = defaults.stringArray(forKey: key) ?? []
        defaults.set(Array(([emoji] + previous.filter { $0 != emoji }).prefix(7)), forKey: key)
    }
}

enum ComposerCompletion {
    struct Query: Equatable { let range: NSRange; let marker: String; let text: String }
    private static let trigger = try! NSRegularExpression(pattern: #"(?:^|[\s(])([@#:])([^\s]*?)$"#)
    static func query(in text: String, selection: NSRange) -> Query? {
        let ns = text as NSString
        guard selection.length == 0, selection.location != NSNotFound, selection.location <= ns.length else { return nil }
        let prefix = ns.substring(to: selection.location)
        return reference(in: prefix, selection: selection)
    }
    private static func reference(in prefix: String, selection: NSRange) -> Query? {
        // Do not complete code fences or inline code, URLs, or email addresses.
        let fences = prefix.components(separatedBy: "```").count - 1
        let line = prefix.components(separatedBy: .newlines).last ?? ""
        guard fences.isMultiple(of: 2), line.filter({ $0 == "`" }).count.isMultiple(of: 2),
              let match = trigger.firstMatch(in: prefix, range: NSRange(location: 0, length: (prefix as NSString).length)) else { return nil }
        let marker = (prefix as NSString).substring(with: match.range(at: 1))
        let query = (prefix as NSString).substring(with: match.range(at: 2))
        guard !query.contains("/"), marker != ":" || !query.contains(":") else { return nil }
        return Query(range: NSRange(location: match.range(at: 1).location, length: selection.location - match.range(at: 1).location), marker: marker, text: query)
    }
    static func suggestions(for query: Query, candidates: [ComposerSuggestion]) -> [ComposerSuggestion] {
        if query.marker == ":" {
            let custom = candidates.filter { $0.insertion.hasPrefix(":") && (query.text.isEmpty || $0.search.localizedCaseInsensitiveContains(query.text)) }
            let unicode = EmojiCatalog.matching(query.text).prefix(8).map {
                ComposerSuggestion(insertion: $0.emoji, label: $0.emoji + "  " + $0.description, search: $0.search)
            }
            return Array((custom + unicode).prefix(8))
        }
        return Array(candidates.filter {
            $0.insertion.hasPrefix(query.marker) && (query.text.isEmpty || $0.search.localizedCaseInsensitiveContains(query.text))
        }.prefix(8))
    }
}

/// Store keys only: custom favorites belong to one server/account, never to a catalog URL.
struct EmojiFavorites {
    var defaults: UserDefaults = .standard
    var scope: String?
    private let unicodeKey = "favoriteUnicodeEmojis"
    private var customKey: String? { scope.map { "favoriteCustomEmojis." + $0 } }
    var keys: Set<String> {
        Set(defaults.stringArray(forKey: unicodeKey) ?? []).union(customKey.flatMap { defaults.stringArray(forKey: $0) } ?? [])
    }
    func toggle(_ emoji: String, custom: Bool) {
        let key: String
        if custom {
            guard CustomEmoji.validKey(emoji), let customKey else { return }
            key = customKey
        } else {
            guard EmojiCatalog.byEmoji[emoji] != nil else { return }
            key = unicodeKey
        }
        var saved = defaults.stringArray(forKey: key) ?? []
        if saved.contains(emoji) { saved.removeAll { $0 == emoji } }
        else { saved.append(emoji) }
        defaults.set(Array(saved.suffix(256)), forKey: key)
    }
}
