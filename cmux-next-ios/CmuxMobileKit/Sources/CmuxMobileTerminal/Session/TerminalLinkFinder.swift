import Foundation

/// A web link in the terminal's rows: what a tap on it opens (the Mac's Cmd-click,
/// `TerminalHostDelegate.openWeb` and `TerminalWrappedLink`).
public struct TerminalLink: Equatable, Sendable {
    /// One row's piece of the link, in cells (`end` inclusive).
    public struct Segment: Equatable, Sendable {
        public var row: Int
        public var start: Int
        public var end: Int

        public init(row: Int, start: Int, end: Int) {
            self.row = row
            self.start = start
            self.end = end
        }
    }

    public var url: URL
    public var segments: [Segment]

    public init(url: URL, segments: [Segment]) {
        self.url = url
        self.segments = segments
    }

    /// An `http(s)` page: a tap on it opens it. A file path opens from the selection's
    /// menu only (a tap on a path in the shell is a tap on the terminal).
    public var isWeb: Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }
}

/// Finds the link under a cell of the terminal's rows, the way the Mac does for a
/// Cmd-click: on the row itself, or across rows when a program broke the URL onto
/// several rows (Claude Code and Codex wrap long text with their own line breaks): a
/// row whose last word reaches the right edge goes on with the next row's first word
/// (a port of the Mac's `TerminalWrappedLink`), and so does a path a word wrapper broke
/// after a `/` or `-` short of the edge because its next piece did not fit (Codex).
///
/// A link is an `http(s)://` or `file://` URL, a bare loopback address with a port
/// (`localhost:3000/api`, read as `http://`), or an absolute path (`/Users/me/a.swift:12`,
/// a `file://` URL without its line and column) or one under the home folder (`~/a.html`):
/// what Ghostty's Cmd-click opens on the Mac.
///
/// ```swift
/// let finder = TerminalLinkFinder(rows: ["see https://cmux.com/docs now"], firstRow: 40, columns: 80)
/// finder.link(row: 40, column: 10)?.url  // https://cmux.com/docs
/// ```
public struct TerminalLinkFinder: Sendable {
    /// How far from the right edge a row's last word may end and still be broken by
    /// the program (a right margin), when the next row's word carries URL punctuation.
    static let edgeSlack = 3
    /// What a URL's continuation has that a prose word on the next row does not.
    static let continuationMarks: Set<Character> = ["/", "?", "=", "&", "%", "#"]
    /// Where a program's word wrapper may break a word too long for the row (Codex breaks
    /// a path after a `/` or a `-`), with no space and short of the edge.
    static let wrapBreaks: Set<Character> = ["/", "-"]
    /// Rows looked at above and below the tapped one.
    public static let reach = 6

    private let grid: [TerminalCellRow]
    private let firstRow: Int

    /// `rows[i]` is the text of row `firstRow + i`, one `Character` per grapheme as
    /// Ghostty reads it (a wide character takes two cells). A row that could not be
    /// read is empty.
    public init(rows: [String], firstRow: Int, columns: Int) {
        grid = rows.map { TerminalCellRow($0, columns: max(1, columns)) }
        self.firstRow = firstRow
    }

    /// The link that covers (`row`, `column`), or nil.
    public func link(row: Int, column: Int) -> TerminalLink? {
        let index = row - firstRow
        guard grid.indices.contains(index), let hit = grid[index].word(at: column) else { return nil }

        var pieces = [(index: index, word: hit)]
        // Back while the earlier row's last word was broken at the edge and this word starts its row.
        var current = index
        while current > grid.startIndex, pieces[0].word == grid[current].firstWord,
              let previous = grid[current - 1].lastWord,
              grid[current - 1].continues(previous, onto: grid[current].text(pieces[0].word)) {
            current -= 1
            pieces.insert((current, previous), at: 0)
        }
        // On while this word was broken at the edge and the next row starts with a word.
        current = index
        while current + 1 < grid.endIndex, let last = pieces.last?.word, last == grid[current].lastWord,
              let next = grid[current + 1].firstWord, grid[current].continues(last, onto: grid[current + 1].text(next)) {
            current += 1
            pieces.append((current, next))
        }

        // Cell offsets of each piece in the joined text, to find the URL around the tap.
        var joined = "", offsets: [Int] = []
        for piece in pieces {
            offsets.append(joined.count)
            joined += grid[piece.index].text(piece.word)
        }
        let hitPiece = pieces.firstIndex { $0.index == index } ?? 0
        let hitOffset = offsets[hitPiece] + grid[index].characterOffset(of: column, in: hit)
        guard let (range, url) = Self.matches(in: Array(joined)).first(where: { $0.range.contains(hitOffset) }) else { return nil }

        var segments: [TerminalLink.Segment] = []
        for (piece, offset) in zip(pieces, offsets) {
            let length = piece.word.characters.count
            let lower = max(range.lowerBound, offset), upper = min(range.upperBound, offset + length)
            guard lower < upper else { continue }
            let cells = grid[piece.index]
            segments.append(TerminalLink.Segment(row: firstRow + piece.index,
                                                 start: cells.column(ofCharacter: piece.word.characters.lowerBound + lower - offset),
                                                 end: cells.endColumn(ofCharacter: piece.word.characters.lowerBound + upper - offset - 1)))
        }
        guard !segments.isEmpty else { return nil }
        return TerminalLink(url: url, segments: segments)
    }

    /// The links a selection touches (``links(touching:)``), at most this many rows: a
    /// longer selection (Select All) is text to copy, not a link to open.
    public static let selectionRowLimit = 12

    /// Every distinct link a selection touches, in reading order: a link counts when any
    /// selected cell is part of it, one character of a URL a program broke over several
    /// rows included. `spans` are the selection's rows and column ranges
    /// (``TerminalTextSelection/rowSpans(columns:)``); give the finder ``reach`` rows
    /// around them so a broken link's other rows are in it. Empty past
    /// ``selectionRowLimit`` rows.
    public func links(touching spans: [(row: Int, columns: Range<Int>)]) -> [TerminalLink] {
        guard spans.count <= Self.selectionRowLimit else { return [] }
        var found: [TerminalLink] = []
        var looked = Set<TerminalCellPoint>()
        for span in spans {
            let index = span.row - firstRow
            guard grid.indices.contains(index) else { continue }
            for column in span.columns {
                let cell = TerminalCellPoint(row: span.row, column: column)
                guard !looked.contains(cell), grid[index].word(at: column) != nil else { continue }
                looked.insert(cell)
                guard let link = link(row: span.row, column: column) else { continue }
                // The link's other cells find the same link: look once.
                for segment in link.segments {
                    for column in segment.start...segment.end { looked.insert(TerminalCellPoint(row: segment.row, column: column)) }
                }
                if !found.contains(where: { $0.url == link.url }) { found.append(link) }
            }
        }
        return found
    }

    /// Every link in `characters` (one word, or the words a program broke over rows), left
    /// to right. A URL is read first, so its own path is never a file path too.
    static func matches(in characters: [Character]) -> [(range: Range<Int>, url: URL)] {
        var found: [(range: Range<Int>, url: URL)] = []
        var index = 0
        while index < characters.count {
            if let match = schemeURL(in: characters, at: index) ?? loopback(in: characters, at: index) ?? path(in: characters, at: index) {
                found.append(match)
                index = match.range.upperBound
            } else {
                index += 1
            }
        }
        return found
    }

    /// Where a link that starts at `start` ends: its link characters, less trailing
    /// sentence punctuation and a closing parenthesis it did not open.
    private static func linkEnd(in characters: [Character], from start: Int) -> Int {
        var end = start
        while end < characters.count, isLinkCharacter(characters[end]) { end += 1 }
        while end > start, ".,;:!?'\"".contains(characters[end - 1]) { end -= 1 }
        if end > start, characters[end - 1] == ")",
           characters[start..<end].filter({ $0 == "(" }).count < characters[start..<end].filter({ $0 == ")" }).count {
            end -= 1
        }
        return end
    }

    private static func hasPrefix(_ characters: [Character], at start: Int, _ prefix: String) -> Bool {
        start + prefix.count <= characters.count && String(characters[start..<start + prefix.count]).lowercased() == prefix
    }

    /// `http://`, `https://` or `file://` at `start`, with a host (web) or a path (file).
    private static func schemeURL(in characters: [Character], at start: Int) -> (range: Range<Int>, url: URL)? {
        guard let scheme = ["https://", "http://", "file://"].first(where: { hasPrefix(characters, at: start, $0) }) else { return nil }
        let end = linkEnd(in: characters, from: start)
        guard end > start + scheme.count, let url = URL(string: String(characters[start..<end])) else { return nil }
        if scheme == "file://" {
            // `file://host/path` (ls --hyperlink's form): the path, on the terminal's Mac.
            guard url.path.count > 1 else { return nil }
            return (start..<end, URL(fileURLWithPath: url.path))
        }
        guard url.host()?.isEmpty == false else { return nil }
        return (start..<end, url)
    }

    /// Hosts that are always the terminal's own Mac, printed bare by dev servers.
    static let loopbackHosts = ["localhost:", "127.0.0.1:", "0.0.0.0:", "[::1]:"]

    /// `localhost:3000/path` at `start` (a word's start, a port after the colon), as `http://`.
    private static func loopback(in characters: [Character], at start: Int) -> (range: Range<Int>, url: URL)? {
        guard start == 0 || !isHostCharacter(characters[start - 1]),
              let host = loopbackHosts.first(where: { hasPrefix(characters, at: start, $0) }),
              start + host.count < characters.count, characters[start + host.count].isNumber else { return nil }
        let end = linkEnd(in: characters, from: start)
        guard let url = URL(string: "http://" + String(characters[start..<end])), url.port != nil else { return nil }
        return (start..<end, url)
    }

    /// An absolute path at `start`: a `/` that starts a word (or follows `(`, `=`, a quote),
    /// with at least two parts (`/tmp/a`; not `and/or`, not `/s`), or a path under the home
    /// folder, `~/` and at least one part (`~/Development/report.html`, as agents print paths;
    /// ``TerminalSelectionLink/homeURL(_:)``). A trailing `:line` or `:line:column` stays in
    /// the range but not in the URL.
    private static func path(in characters: [Character], at start: Int) -> (range: Range<Int>, url: URL)? {
        let home = characters[start] == "~"
        let slash = home ? start + 1 : start
        guard slash < characters.count, characters[slash] == "/", slash + 1 < characters.count, characters[slash + 1] != "/",
              start == 0 || "([='\"".contains(characters[start - 1]) else { return nil }
        let end = linkEnd(in: characters, from: start)
        guard end > slash else { return nil }
        var path = String(characters[slash..<end])
        // `file.swift:12:5`: the editor's place, not part of the file's name.
        while let colon = path.lastIndex(of: ":"), path.index(after: colon) < path.endIndex,
              path[path.index(after: colon)...].allSatisfy(\.isNumber) {
            path = String(path[..<colon])
        }
        let parts = path.split(separator: "/")
        guard parts.count >= (home ? 1 : 2), parts.allSatisfy({ $0.contains { $0.isLetter || $0.isNumber } }) else { return nil }
        return (start..<end, home ? TerminalSelectionLink.homeURL("~" + path) : URL(fileURLWithPath: path))
    }

    /// What may come right before a bare host and still be part of a longer name.
    private static func isHostCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || ".-_".contains(character)
    }

    /// RFC 3986 characters plus `%`: what a printed URL is made of.
    static func isLinkCharacter(_ character: Character) -> Bool {
        guard character.isASCII, let ascii = character.asciiValue else { return false }
        if character.isLetter || character.isNumber { return true }
        return "-._~:/?#[]@!$&'()*+,;=%".utf8.contains(ascii)
    }

    /// Characters a program draws around text, never part of a link: box drawing
    /// (frames), block elements and Claude Code's tool-output elbow.
    static func isFrameCharacter(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return (0x2500...0x259F).contains(scalar.value) || character == "⎿" || character == "▌"
    }
}

/// One row as cells: each character with the column it starts at and its width.
struct TerminalCellRow: Sendable {
    struct Word: Equatable {
        /// Indices into `characters`.
        var characters: Range<Int>
    }

    let characters: [Character]
    let starts: [Int]
    let widths: [Int]
    let columns: Int

    init(_ text: String, columns: Int) {
        var characters: [Character] = [], starts: [Int] = [], widths: [Int] = []
        var column = 0
        for character in text where character != "\n" && character != "\r\n" {
            let width = Self.width(of: character)
            characters.append(character)
            starts.append(column)
            widths.append(width)
            column += width
        }
        self.characters = characters
        self.starts = starts
        self.widths = widths
        self.columns = columns
    }

    /// The link word that covers `column`, if that cell holds a link character.
    func word(at column: Int) -> Word? {
        guard let index = starts.indices.last(where: { starts[$0] <= column }),
              column < starts[index] + widths[index],
              TerminalLinkFinder.isLinkCharacter(characters[index]) else { return nil }
        var lower = index, upper = index + 1
        while lower > 0, TerminalLinkFinder.isLinkCharacter(characters[lower - 1]) { lower -= 1 }
        while upper < characters.count, TerminalLinkFinder.isLinkCharacter(characters[upper]) { upper += 1 }
        return Word(characters: lower..<upper)
    }

    /// The row's first word after indentation and frame characters.
    var firstWord: Word? {
        guard let index = characters.firstIndex(where: { !$0.isWhitespace && !TerminalLinkFinder.isFrameCharacter($0) }),
              TerminalLinkFinder.isLinkCharacter(characters[index]) else { return nil }
        return word(at: starts[index])
    }

    /// The row's last word before trailing spaces and frame characters.
    var lastWord: Word? {
        guard let index = characters.lastIndex(where: { !$0.isWhitespace && !TerminalLinkFinder.isFrameCharacter($0) }),
              TerminalLinkFinder.isLinkCharacter(characters[index]) else { return nil }
        return word(at: starts[index])
    }

    /// Whether `word`, the row's last, was broken by the program and goes on as `next`
    /// on the next row: it ends at the row's last cell, or right before a frame border,
    /// or within the edge slack when `next` carries URL punctuation.
    func continues(_ word: Word, onto next: String) -> Bool {
        guard !word.characters.isEmpty else { return false }
        let end = endColumn(ofCharacter: word.characters.upperBound - 1)
        if end >= columns - 1 { return true }
        // The row's outer frame border after at most one space (`… url │` at the edge).
        let after = characters[word.characters.upperBound...].drop(while: { $0 == " " })
        let gap = characters[word.characters.upperBound...].prefix(while: { $0 == " " }).count
        if gap <= 1, let border = after.first, TerminalLinkFinder.isFrameCharacter(border),
           after.dropFirst().allSatisfy(\.isWhitespace),
           endColumn(ofCharacter: characters.count - after.count) >= columns - 1 - TerminalLinkFinder.edgeSlack {
            return true
        }
        if end >= columns - 1 - TerminalLinkFinder.edgeSlack && next.contains(where: { TerminalLinkFinder.continuationMarks.contains($0) }) {
            return true
        }
        return wrappedAtBreak(word, end: end, onto: next)
    }

    /// Whether a wrapper that breaks long words after `/` and `-` (Codex's) broke `word`
    /// there and went on with `next`: the word ends in one of them, the next row's first
    /// piece (up to its own break) would not have fit after it on this row (with the edge
    /// slack: the grid may be a little wider than the width the program wrapped for), and
    /// that row reads as more of a path: another `/`, a file's extension, a number (a pull
    /// request's), or the `)` that closes a `(` opened before the path. Such a row ends
    /// short of the edge by up to that piece's width, so the edge tests above miss it.
    /// A wrapper that breaks at spaces after a path ending in `/` before a file's name
    /// (`Saved to /tmp/out/` then `README.md has…`) reads the same, and is joined too.
    func wrappedAtBreak(_ word: Word, end: Int, onto next: String) -> Bool {
        let text = characters[word.characters]
        guard let last = text.last, TerminalLinkFinder.wrapBreaks.contains(last), text.contains("/") else { return false }
        let piece = next.firstIndex(where: { TerminalLinkFinder.wrapBreaks.contains($0) }).map { next.distance(from: next.startIndex, to: $0) + 1 } ?? next.count
        guard end + piece > columns - 1 - TerminalLinkFinder.edgeSlack else { return false }
        let chars = Array(next)
        if chars.contains("/") || chars.indices.dropLast().contains(where: { chars[$0] == "." && (chars[$0 + 1].isLetter || chars[$0 + 1].isNumber) }) {
            return true
        }
        let tail = next.reversed().drop(while: { ".,;:!?'\"".contains($0) })
        // The `(` may open its own word on the row (`(in /Users/…/`): count the row up to the word.
        let before = characters[..<word.characters.upperBound]
        let closes = tail.first == ")" && before.filter({ $0 == "(" }).count > before.filter({ $0 == ")" }).count
        let body = tail.drop(while: { $0 == ")" })
        return !body.isEmpty && (closes || body.allSatisfy(\.isNumber))
    }

    func text(_ word: Word) -> String { String(characters[word.characters]) }

    func column(ofCharacter index: Int) -> Int { starts[index] }

    func endColumn(ofCharacter index: Int) -> Int { starts[index] + widths[index] - 1 }

    /// The character offset of `column` inside `word`.
    func characterOffset(of column: Int, in word: Word) -> Int {
        let index = word.characters.last { starts[$0] <= column } ?? word.characters.lowerBound
        return index - word.characters.lowerBound
    }

    /// The character index whose cell covers `column`, if any.
    func characterIndex(atColumn column: Int) -> Int? {
        guard let index = starts.indices.last(where: { starts[$0] <= column }), column < starts[index] + widths[index] else { return nil }
        return index
    }

    /// Cells a character takes: two for East Asian wide and emoji presentation.
    static func width(of character: Character) -> Int {
        guard let scalar = character.unicodeScalars.first else { return 1 }
        if character.isASCII { return 1 }
        // An emoji presentation, by default or by VS16 (`⚠️`), takes two cells as in Ghostty.
        if scalar.properties.isEmojiPresentation || character.unicodeScalars.contains("\u{FE0F}") { return 2 }
        switch scalar.value {
        case 0x1100...0x115F, 0x2E80...0x303E, 0x3041...0x33FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xA000...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60,
             0xFFE0...0xFFE6, 0x20000...0x3FFFD:
            return 2
        default:
            return 1
        }
    }
}
