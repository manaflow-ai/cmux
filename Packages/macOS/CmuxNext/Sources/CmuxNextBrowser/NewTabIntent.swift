public import Foundation

/// What the new tab field's text means (plans/cmux-next/new-tab.md section
/// 3.1), for the paths with no page: CLI, MCP, palette. The page decides
/// with `webviews/src/agent-session/acpmux/newTabIntent.ts`; both pass
/// `webviews/test/fixtures/new-tab-intents.json`.
public nonisolated enum NewTabIntent: Equatable, Sendable {
    case none
    /// `!` first: the tab becomes a terminal with `command` typed (not run).
    case terminal(command: String)
    /// An address the browser loads.
    case url(String)
    /// Plain text: a prompt for an agent. A web search is an explicit
    /// choice (a row, `newTab.submit --arg search=true`), never a mode (R86).
    case prompt(String)
    /// Text no surface may load, search or send: an old Mac Screen pairing
    /// link (`pairing_link`, it carried a room secret). Before every other
    /// rule, `!` included.
    case refused(reason: String)

    public static let pairingLinkReason = "pairing_link"

    public static let terminalPrefix: Character = "!"

    /// File extensions that are also top-level domains or look like one: a
    /// bare `name.ext` with one is text; a scheme, `www.`, a port or a path
    /// makes it an address (decision Q4).
    public static let fileExtensions: Set<String> = [
        "c", "cc", "cfg", "cjs", "conf", "cpp", "cs", "css", "csv", "dart", "env", "ex", "exs", "gif", "go",
        "gradle", "gz", "h", "hpp", "html", "ini", "java", "jpeg", "jpg", "js", "json", "jsx", "kt", "lock",
        "log", "lua", "md", "mdx", "mjs", "mts", "nix", "pdf", "php", "pl", "plist", "png", "py", "rb", "rs",
        "scss", "sh", "sql", "svelte", "svg", "swift", "tar", "toml", "ts", "tsx", "txt", "vue", "xml",
        "yaml", "yml", "zig", "zip", "zsh",
    ]

    public static func classify(_ input: String, home: URL? = FileManager.default.homeDirectoryForCurrentUser) -> NewTabIntent {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .none }
        if BrowserURLResolver.containsPairingLink(trimmed) { return .refused(reason: pairingLinkReason) }
        if trimmed.first == terminalPrefix {
            return .terminal(command: trimmed.dropFirst().trimmingCharacters(in: .whitespacesAndNewlines))
        }
        if let url = url(for: trimmed, home: home) { return .url(url.absoluteString) }
        return .prompt(trimmed)
    }

    /// A Chromium internal page (`chrome://`, `chrome-extension://`, an
    /// `about:` alias) in canonical form, which opens in a Chromium tab;
    /// else BrowserURLResolver's address (WebKit rules), minus a bare file
    /// name. Without a home folder, `~` and `~/path` are text.
    public static func url(for text: String, home: URL?) -> URL? {
        if let page = ChromiumInternalURL(typed: text) { return page.url }
        if text == "~" || text.hasPrefix("~/"), home == nil { return nil }
        if looksLikeFileName(text) || isSlashCommand(text) || proseAfterAddress(text) { return nil }
        let resolver = BrowserURLResolver(homeDirectory: home ?? URL(filePath: "/"))
        return resolver.url(for: text)
    }

    /// `/resume <id>`, `/model opus`: a slash command with its arguments,
    /// whose first word has no second `/`. Never a file (user 2026-11-20:
    /// New Tab offered `file:///resume%20<id>`); a path with a space after
    /// a folder (`/Users/me/My Notes.txt`) still is one.
    public static func isSlashCommand(_ text: String) -> Bool {
        guard text.first == "/", let space = text.firstIndex(where: \.isWhitespace) else { return false }
        let word = text[text.index(after: text.startIndex)..<space]
        return !word.isEmpty && !word.contains("/")
    }

    /// Words a sentence has and a file or folder name almost never does
    /// (`newTabIntent.ts` `PROSE_WORDS`, the same list).
    static let proseWords: Set<String> = [
        "a", "all", "an", "and", "are", "but", "can", "could", "do", "does", "fix", "for", "from", "get",
        "help", "how", "i", "if", "is", "it", "me", "my", "not", "of", "or", "please", "should", "so",
        "the", "this", "to", "we", "what", "when", "why", "with", "would", "you", "your",
    ]

    /// `~/.local/bin/yab help me get rid of all but the first space`,
    /// `https://github.com/a/b fix this`: an address (a path, an `http(s)` or
    /// `file` URL's path) with a sentence after its first space, which is a
    /// prompt, never the sentence URL-encoded into one address (user
    /// 2026-12-04). What follows the space is more of the name when it is one
    /// word (`https://example.com/a path`), holds a later folder
    /// (`~/My Folder/x`), only words that start with a capital or digit
    /// (`Application Support`), or ends in a file extension; a flag,
    /// a shell operator or a sentence word makes it prose. `newTabIntent.ts`
    /// `proseAfterAddress` is the same rule.
    public static func proseAfterAddress(_ input: String) -> Bool {
        let text = input.filter { !"\n\r\t".contains($0) }
        guard let path = spacedPath(text), let space = path.firstIndex(where: \.isWhitespace) else { return false }
        let words = path[space...].split(whereSeparator: \.isWhitespace)
        guard let last = words.last else { return false }
        if words.contains(where: isFlagOrOperator) { return true }
        if words.contains(where: isProseWord) { return true }
        if words.count == 1 || words.contains(where: { $0.contains("/") }) { return false }
        if words.allSatisfy({ !($0.first?.isLowercase ?? false) }) { return false }
        return !hasExtension(last)
    }

    /// All of a path, or an `http(s)`/`file` URL's path up to its query or
    /// fragment; nil for other text.
    private static func spacedPath(_ text: String) -> Substring? {
        if text.hasPrefix("/") || text.hasPrefix("~/") { return text[...] }
        guard let delimiter = text.range(of: "://") else { return nil }
        let scheme = text[..<delimiter.lowerBound].lowercased()
        guard ["http", "https", "file"].contains(scheme) else { return nil }
        let afterHost = text[delimiter.upperBound...]
        guard let pathStart = afterHost.firstIndex(where: { "/?#".contains($0) }), afterHost[pathStart] == "/" else { return nil }
        let path = afterHost[pathStart...]
        return path.firstIndex(where: { "?#".contains($0) }).map { path[..<$0] } ?? path
    }

    /// `the`, `Fix`, `me,`: a sentence word, any case, trailing punctuation aside.
    private static func isProseWord(_ word: Substring) -> Bool {
        var bare = word.lowercased()
        while let last = bare.last, ".,!?:;".contains(last) { bare.removeLast() }
        return proseWords.contains(bare)
    }

    /// `-x`, `--help`, `|`, `&&`, `>`, `;`.
    private static func isFlagOrOperator(_ word: Substring) -> Bool {
        if word.count <= 2, word.allSatisfy({ "|&<>;".contains($0) }) { return true }
        let flag = word.drop(while: { $0 == "-" })
        let dashes = word.count - flag.count
        return (1...2).contains(dashes) && (flag.first.map { $0.isLetter || $0.isNumber } ?? false)
    }

    /// `Notes.txt`, `PM.mp4`: a dot, then up to 8 letters and digits with a letter.
    private static func hasExtension(_ word: Substring) -> Bool {
        guard let dot = word.lastIndex(of: ".") else { return false }
        let ext = word[word.index(after: dot)...]
        let digits = ext.prefix(while: \.isNumber)
        let rest = ext.dropFirst(digits.count)
        guard let first = rest.first, first.isLetter else { return false }
        return rest.count <= 8 && rest.allSatisfy { $0.isLetter || $0.isNumber }
    }

    /// `node.js`, `readme.md`: one token, no port, no path, no `www.`,
    /// ending in a file extension.
    public static func looksLikeFileName(_ text: String) -> Bool {
        if text.contains(where: { "/?#:".contains($0) || $0.isWhitespace }) { return false }
        let lower = text.lowercased()
        if lower.hasPrefix("www.") { return false }
        guard let dot = lower.lastIndex(of: "."), dot != lower.startIndex else { return false }
        return fileExtensions.contains(String(lower[lower.index(after: dot)...]))
    }
}

/// The fixture's shape: `{"kind": "terminal", "command": "ls"}` and so on,
/// the same JSON the page's `NewTabIntent` type has.
extension NewTabIntent: Codable {
    private enum CodingKeys: String, CodingKey { case kind, command, url, text, reason }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "none": self = .none
        case "terminal": self = .terminal(command: try container.decode(String.self, forKey: .command))
        case "url": self = .url(try container.decode(String.self, forKey: .url))
        case "prompt": self = .prompt(try container.decode(String.self, forKey: .text))
        case "refused": self = .refused(reason: try container.decode(String.self, forKey: .reason))
        case let kind:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "unknown kind \(kind)")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .none: try container.encode("none", forKey: .kind)
        case .terminal(let command):
            try container.encode("terminal", forKey: .kind)
            try container.encode(command, forKey: .command)
        case .url(let url):
            try container.encode("url", forKey: .kind)
            try container.encode(url, forKey: .url)
        case .prompt(let text):
            try container.encode("prompt", forKey: .kind)
            try container.encode(text, forKey: .text)
        case .refused(let reason):
            try container.encode("refused", forKey: .kind)
            try container.encode(reason, forKey: .reason)
        }
    }
}
