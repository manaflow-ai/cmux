public import Foundation

/// The `Host` aliases of one OpenSSH config file: the names a person types after `ssh`, which
/// New Remote Group offers as hosts (remote-groups-DESIGN.md slice E).
///
/// Patterns (`*`, `?`, `!`) are not hosts and are skipped, as are `Match` blocks; each alias is
/// kept once, first spelling wins (OpenSSH matches host names case-insensitively). `Include`
/// arguments are returned unexpanded for the caller to read (``includes``).
///
/// ```swift
/// let hosts = SSHConfigHosts(text: try String(contentsOf: configURL, encoding: .utf8))
/// hosts.aliases // ["mini", "linux-vm"]
/// ```
public nonisolated struct SSHConfigHosts: Equatable, Sendable {
    /// The aliases in file order.
    public let aliases: [String]
    /// The `Include` arguments in file order (`~/.ssh/config.d/*`, relative paths are under `~/.ssh`).
    public let includes: [String]

    /// Parses a config file's text.
    /// - Parameter text: the file's contents.
    public init(text: String) {
        var aliases: [String] = []
        var seen: Set<String> = []
        var includes: [String] = []
        let utf8 = text.utf8
        let end = utf8.endIndex
        var cursor = utf8.startIndex
        while cursor < end {
            while cursor < end, utf8[cursor] == 0x0A || utf8[cursor] == 0x0D { cursor = utf8.index(after: cursor) }
            guard cursor < end else { break }
            var lineEnd = cursor
            var hasNonASCII = false
            while lineEnd < end, utf8[lineEnd] != 0x0A && utf8[lineEnd] != 0x0D {
                if utf8[lineEnd] >= 0x80 { hasNonASCII = true }
                lineEnd = utf8.index(after: lineEnd)
            }
            let lineStart = cursor
            cursor = lineEnd
            if hasNonASCII {
                Self.parseUnicodeLine(String(decoding: utf8[lineStart..<lineEnd], as: UTF8.self),
                                      aliases: &aliases, seen: &seen, includes: &includes)
                continue
            }
            var s = lineStart
            while s < lineEnd, utf8[s] == 0x20 || utf8[s] == 0x09 { s = utf8.index(after: s) }
            guard s < lineEnd, utf8[s] != 0x23 else { continue }
            var kwEnd = s
            while kwEnd < lineEnd {
                let b = utf8[kwEnd]
                if b == 0x20 || b == 0x09 || b == 0x3D { break }
                kwEnd = utf8.index(after: kwEnd)
            }
            let kwLen = utf8.distance(from: s, to: kwEnd)
            let isHost = kwLen == 4 && Self.asciiEqualsLower(utf8[s..<kwEnd], Self.hostKeyword)
            let isInclude = !isHost && kwLen == 7 && Self.asciiEqualsLower(utf8[s..<kwEnd], Self.includeKeyword)
            guard isHost || isInclude else { continue }
            var argIdx = kwEnd
            while argIdx < lineEnd, utf8[argIdx] == 0x20 || utf8[argIdx] == 0x09 { argIdx = utf8.index(after: argIdx) }
            if argIdx < lineEnd, utf8[argIdx] == 0x3D { argIdx = utf8.index(after: argIdx) }
            while argIdx < lineEnd {
                while argIdx < lineEnd, utf8[argIdx] == 0x20 || utf8[argIdx] == 0x09 { argIdx = utf8.index(after: argIdx) }
                guard argIdx < lineEnd else { break }
                let tokStart = argIdx
                var hasWildcard = false
                var hasUpper = false
                while argIdx < lineEnd {
                    let b = utf8[argIdx]
                    if b == 0x20 || b == 0x09 { break }
                    if b == 0x2A || b == 0x3F || b == 0x21 { hasWildcard = true }
                    else if b >= 0x41 && b <= 0x5A { hasUpper = true }
                    argIdx = utf8.index(after: argIdx)
                }
                if isHost {
                    guard !hasWildcard else { continue }
                    let tok = utf8[tokStart..<argIdx]
                    let word = String(decoding: tok, as: UTF8.self)
                    let key = hasUpper ? Self.asciiLowercase(tok) : word
                    if seen.insert(key).inserted { aliases.append(word) }
                } else {
                    includes.append(String(decoding: utf8[tokStart..<argIdx], as: UTF8.self))
                }
            }
        }
        self.aliases = aliases
        self.includes = includes
    }

    private static let hostKeyword: [UInt8] = Array("host".utf8)
    private static let includeKeyword: [UInt8] = Array("include".utf8)

    private static func asciiEqualsLower(_ slice: Substring.UTF8View, _ lower: [UInt8]) -> Bool {
        var idx = slice.startIndex
        for target in lower {
            let b = slice[idx]
            if ((b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b) != target { return false }
            idx = slice.index(after: idx)
        }
        return true
    }

    private static func asciiLowercase(_ slice: Substring.UTF8View) -> String {
        var out = [UInt8](repeating: 0, count: slice.count)
        var i = 0
        for b in slice { out[i] = (b >= 0x41 && b <= 0x5A) ? (b | 0x20) : b; i += 1 }
        return String(decoding: out, as: UTF8.self)
    }

    private static func parseUnicodeLine(_ rawChunk: String, aliases: inout [String], seen: inout Set<String>, includes: inout [String]) {
        for rawLine in rawChunk.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let (keyword, rest) = keywordAndArguments(line)
            let words = rest.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            switch keyword.lowercased() {
            case "host":
                for word in words where !word.contains(where: { "*?!".contains($0) }) {
                    if seen.insert(word.lowercased()).inserted { aliases.append(word) }
                }
            case "include":
                includes.append(contentsOf: words)
            default:
                continue
            }
        }
    }
}

public nonisolated extension SSHConfigHosts {
    /// The aliases of `config` in `directory` and of the files it `Include`s (one level, globs
    /// expanded; `~` is home, a relative path is under `directory`, as OpenSSH reads it). Blocking
    /// file reads through `read`: call it on a blocking lane (`BackgroundWork.run(_:mayBlock: .files)`).
    /// - Parameters:
    ///   - directory: the folder of `config` (`~/.ssh`).
    ///   - home: the home folder `~` names.
    ///   - read: a file's text, nil when it cannot be read (the app passes `String(blockingContentsOfFile:encoding:)`).
    /// - Returns: the aliases in file order; empty when there is no config.
    static func aliases(in directory: URL, home: URL, read: (String) -> String?) -> [String] {
        guard let text = read(directory.appending(path: "config").path) else { return [] }
        let top = SSHConfigHosts(text: text)
        var aliases = top.aliases
        for pattern in top.includes {
            for path in expand(pattern, under: directory, home: home) {
                guard let included = read(path) else { continue }
                aliases += SSHConfigHosts(text: included).aliases
            }
        }
        return aliases
    }
}

/// An `Include` argument's files.
private nonisolated func expand(_ pattern: String, under directory: URL, home: URL) -> [String] {
    let path = pattern.hasPrefix("~/") ? home.appending(path: String(pattern.dropFirst(2))).path
        : pattern.hasPrefix("/") ? pattern : directory.appending(path: pattern).path
    var matches = glob_t()
    defer { globfree(&matches) }
    guard glob(path, 0, nil, &matches) == 0 else { return [] }
    return (0..<Int(matches.gl_pathc)).compactMap { matches.gl_pathv[$0].map { String(cString: $0) } }
}

/// A config line's keyword and the rest: `Host a b`, `Host=a b` and `Host\ta` all name `Host`.
private nonisolated func keywordAndArguments(_ line: String) -> (String, String) {
    guard let end = line.firstIndex(where: { $0 == " " || $0 == "\t" || $0 == "=" }) else { return (line, "") }
    var rest = line[end...].drop(while: { $0 == " " || $0 == "\t" })
    if rest.first == "=" { rest = rest.dropFirst() }
    return (String(line[..<end]), rest.trimmingCharacters(in: .whitespaces))
}
