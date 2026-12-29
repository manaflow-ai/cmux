import Foundation

/// A link Ghostty cannot see whole: a web link or a path a program broke onto several
/// rows itself, or a commit hash. Claude Code, Codex and other full-screen programs wrap
/// long text with their own line breaks, so Ghostty sees one row's piece of the URL or
/// path and a Cmd-click there opened half of it (a path's half names no file, so it was
/// no link at all: `…/reports/composer-ov` above `ernight-claude/index.html`). A row whose
/// last word reaches the right edge continues on the next row's first word; the joined
/// text is a link when it holds an `http(s)://` URL or a path that covers the pointer's
/// cell. A commit hash (`6b3e2bb`) is a link on its own row: Ghostty matches no hashes.
/// A path or a hash is only a candidate: the terminal's link filter
/// (``TerminalLinkFilter``, the click's own resolver) says whether it names a file or a
/// commit. Ghostty matches the rest itself.
nonisolated struct TerminalWrappedLink: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// An `http(s)://` URL: always a link.
        case web
        /// A path: a link when the link filter finds the file.
        case path
        /// A commit hash: a link when the link filter finds the commit.
        case commit
    }

    /// One row's piece, in viewport cells (`end` inclusive).
    struct Segment: Equatable, Sendable {
        var row: Int
        var start: Int
        var end: Int
    }

    var text: String
    var segments: [Segment]
    var kind: Kind = .web

    /// How far from the right edge a row's last word may end and still be
    /// broken by the program (a right margin), when the next row's word carries
    /// URL punctuation. A word that reaches the last column always continues.
    static let edgeSlack = 3
    /// What a URL's continuation has that a prose word on the next row does not.
    static let continuationMarks: Set<Character> = ["/", "?", "=", "&", "%", "#"]
    /// Rows looked at above and below the pointer.
    static let reach = 6

    /// The wrapped link under (`column`, `row`), from the viewport rows around it.
    /// `rows[row - firstRow]` is the text of viewport row `row`, one `Character` per
    /// grapheme as Ghostty reads it; a wide character takes two cells. `hint`: the link Ghostty
    /// reports under the pointer; rows whose words join into part of it continue whatever their
    /// edge (Ghostty joined a row the terminal wrapped, but underlines only the pointer's row).
    static func find(rows: [String], firstRow: Int, columns: Int, column: Int, row: Int, hint: String? = nil) -> TerminalWrappedLink? {
        let index = row - firstRow
        guard rows.indices.contains(index) else { return nil }
        let centerCells = Cells(rows[index], columns: columns)
        guard let hit = centerCells.word(at: column) else { return nil }

        // Build adjacent rows lazily: most hovers never continue beyond the pointer's row.
        var grid = [Cells?](repeating: nil, count: rows.count)
        grid[index] = centerCells
        func cellsAt(_ i: Int) -> Cells {
            if let cached = grid[i] { return cached }
            let built = Cells(rows[i], columns: columns)
            grid[i] = built
            return built
        }

        var pieces = [(row: row, word: hit)]
        var chain = centerCells.text(hit)
        let inHint = { (text: String) in hint?.contains(text) ?? false }
        // Back while the earlier row's last word was broken at the edge and this word starts its row.
        var current = index
        while current > 0 {
            let curCells = cellsAt(current)
            guard pieces[0].word == curCells.firstWord else { break }
            let prevCells = cellsAt(current - 1)
            guard let previous = prevCells.lastWord else { break }
            let curFirstText = curCells.text(pieces[0].word)
            let prevText = prevCells.text(previous)
            guard prevCells.continues(previous, onto: curFirstText) || inHint(prevText + chain) else { break }
            current -= 1
            pieces.insert((firstRow + current, previous), at: 0)
            chain = prevText + chain
        }
        // On while this word was broken at the edge and the next row starts with a word.
        current = index
        while current + 1 < rows.count {
            let curCells = cellsAt(current)
            guard let last = pieces.last?.word, last == curCells.lastWord else { break }
            let nextCells = cellsAt(current + 1)
            guard let next = nextCells.firstWord else { break }
            let nextText = nextCells.text(next)
            guard curCells.continues(last, onto: nextText) || inHint(chain + nextText) else { break }
            current += 1
            pieces.append((firstRow + current, next))
            chain += nextText
        }
        guard pieces.count > 1 else { return commit(centerCells, hit: hit, row: row) }

        // Cell offsets of each piece in the joined text, to find the URL around the pointer.
        var offsets: [Int] = []
        offsets.reserveCapacity(pieces.count)
        var joinedCharacters: [Character] = []
        joinedCharacters.reserveCapacity(chain.count)
        for piece in pieces {
            offsets.append(joinedCharacters.count)
            let c = cellsAt(piece.row - firstRow)
            joinedCharacters.append(contentsOf: c.characters[piece.word.characters])
        }
        let hitOffset = offsets[pieces.firstIndex { $0.row == row } ?? 0]
            + centerCells.characterOffset(of: column, in: hit)
        let kind: Kind
        let url: Range<Int>
        if let web = webURL(in: joinedCharacters, covering: hitOffset) {
            (kind, url) = (.web, web)
        } else if let path = path(in: joinedCharacters, covering: hitOffset) {
            (kind, url) = (.path, path)
        } else {
            // A hash that ends at the right edge above a row of prose joins it, and the join is
            // no link: the hash on its own row still is one.
            return commit(centerCells, hit: hit, row: row)
        }

        var segments: [Segment] = []
        segments.reserveCapacity(pieces.count)
        for (piece, offset) in zip(pieces, offsets) {
            let length = piece.word.characters.count
            let lower = max(url.lowerBound, offset), upper = min(url.upperBound, offset + length)
            guard lower < upper else { continue }
            let cells = cellsAt(piece.row - firstRow)
            segments.append(Segment(row: piece.row,
                                    start: cells.column(ofCharacter: piece.word.characters.lowerBound + lower - offset),
                                    end: cells.endColumn(ofCharacter: piece.word.characters.lowerBound + upper - offset - 1)))
        }
        guard segments.count > 1 else { return nil }
        return TerminalWrappedLink(text: String(joinedCharacters[url]), segments: segments, kind: kind)
    }

    /// The hash shortest and longest a program prints: `git log --oneline`'s 7 to a full SHA-1.
    static let commitLengths = 7...40

    /// The commit hash `hit` is on its own row: 7 to 40 lowercase hex digits with at least one
    /// letter (a run of digits is a number), around which only quotes or punctuation stand.
    private static func commit(_ cells: Cells, hit: Cells.Word, row: Int) -> TerminalWrappedLink? {
        var characters = cells.characters[hit.characters]
        var lower = hit.characters.lowerBound
        while let first = characters.first, "\"'`([<".contains(first) { characters.removeFirst(); lower += 1 }
        while let last = characters.last, "\"'`)]>.,;:!?".contains(last) { characters.removeLast() }
        guard commitLengths.contains(characters.count),
              characters.allSatisfy({ $0.isASCII && $0.isHexDigit && !$0.isUppercase }),
              characters.contains(where: \.isLetter) else { return nil }
        let segment = Segment(row: row, start: cells.column(ofCharacter: lower),
                              end: cells.endColumn(ofCharacter: lower + characters.count - 1))
        return TerminalWrappedLink(text: String(characters), segments: [segment], kind: .commit)
    }

    /// The path in `characters` around character `offset`: the joined word without the quotes,
    /// brackets and sentence punctuation around it, when it has a `/` past its first character
    /// or starts at `/` or `~/` (`/Users/me/a.html`, `~/notes.md`, `src/app.ts:3`).
    private static func path(in characters: [Character], covering offset: Int) -> Range<Int>? {
        var start = 0, end = characters.count
        while start < end, "\"'`([<{".contains(characters[start]) { start += 1 }
        while end > start, "\"'`)]>}.,;:!?".contains(characters[end - 1]) { end -= 1 }
        guard start <= offset, offset < end else { return nil }
        var hasSlash = false
        var i = start
        while i < end {
            let c = characters[i]
            if c == "@" { return nil }
            if c == "/" { hasSlash = true }
            if c == ":", i + 2 < end, characters[i + 1] == "/", characters[i + 2] == "/" { return nil }
            i += 1
        }
        guard hasSlash else { return nil }
        return start..<end
    }

    /// The `http(s)://` URL in `characters` that covers character `offset`, without trailing
    /// sentence punctuation.
    private static func webURL(in characters: [Character], covering offset: Int) -> Range<Int>? {
        var searchFrom = 0
        while let start = schemeStart(in: characters, from: searchFrom) {
            var end = start
            while end < characters.count, isLinkCharacter(characters[end]) { end += 1 }
            while end > start, ".,;:!?'\"".contains(characters[end - 1]) { end -= 1 }
            if end > start, characters[end - 1] == ")" {
                var openParens = 0
                var closeParens = 0
                for idx in start..<end {
                    let c = characters[idx]
                    if c == "(" { openParens += 1 } else if c == ")" { closeParens += 1 }
                }
                if openParens < closeParens { end -= 1 }
            }
            if start <= offset, offset < end { return start..<end }
            searchFrom = max(end, start + 1)
        }
        return nil
    }

    private static func schemeStart(in characters: [Character], from: Int) -> Int? {
        let count = characters.count
        guard from + 7 <= count else { return nil }
        for start in from..<(count - 6) where characters[start] == "h" {
            guard characters[start + 1] == "t", characters[start + 2] == "t", characters[start + 3] == "p" else { continue }
            if start + 8 <= count, characters[start + 4] == "s",
               characters[start + 5] == ":", characters[start + 6] == "/", characters[start + 7] == "/" {
                return start
            }
            if characters[start + 4] == ":", characters[start + 5] == "/", characters[start + 6] == "/" {
                return start
            }
        }
        return nil
    }

    private static let linkMaskLo: UInt64 = {
        var m: UInt64 = 0
        for b in UInt8(0x30)...UInt8(0x39) { m |= 1 << UInt64(b) }
        for b in "-._~:/?#[]@!$&'()*+,;=%".utf8 where b < 64 { m |= 1 << UInt64(b) }
        return m
    }()
    private static let linkMaskHi: UInt64 = {
        var m: UInt64 = 0
        for b in UInt8(0x41)...UInt8(0x5A) { m |= 1 << UInt64(b - 64) }
        for b in UInt8(0x61)...UInt8(0x7A) { m |= 1 << UInt64(b - 64) }
        for b in "-._~:/?#[]@!$&'()*+,;=%".utf8 where b >= 64 { m |= 1 << UInt64(b - 64) }
        return m
    }()

    /// RFC 3986 characters plus `%`: what a printed URL is made of.
    @inline(__always)
    static func isLinkCharacter(_ character: Character) -> Bool {
        guard let ascii = character.asciiValue else { return false }
        if ascii < 64 { return (linkMaskLo & (1 &<< UInt64(ascii))) != 0 }
        return (linkMaskHi & (1 &<< UInt64(ascii - 64))) != 0
    }

    /// Characters a program draws around text, never part of a link: box drawing
    /// (frames), block elements and Claude Code's tool-output elbow.
    static func isFrameCharacter(_ character: Character) -> Bool {
        guard let scalar = character.unicodeScalars.first else { return false }
        return (0x2500...0x259F).contains(scalar.value) || character == "⎿" || character == "▌"
    }
}

/// One viewport row as cells: each character with the column it starts at.
private nonisolated struct Cells {
    struct Word: Equatable {
        /// Indices into `characters`.
        var characters: Range<Int>
    }

    let characters: [Character]
    let starts: [Int]
    let widths: [Int]
    let columns: Int

    init(_ text: String, columns: Int) {
        let cap = min(text.utf8.count, max(columns, 16))
        var characters: [Character] = [], starts: [Int] = [], widths: [Int] = []
        characters.reserveCapacity(cap)
        starts.reserveCapacity(cap)
        widths.reserveCapacity(cap)
        var column = 0
        for character in text where character != "\n" {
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

    /// Binary search for the last character index with `starts[idx] <= column`.
    @inline(__always)
    private func indexAtOrBefore(_ column: Int, in range: Range<Int>) -> Int? {
        guard !range.isEmpty, starts[range.lowerBound] <= column else { return nil }
        var lo = range.lowerBound
        var hi = range.upperBound - 1
        while lo < hi {
            let mid = lo + (hi - lo + 1) / 2
            if starts[mid] <= column { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// The link word that covers `column`, if that cell holds a link character.
    func word(at column: Int) -> Word? {
        guard let index = indexAtOrBefore(column, in: 0..<starts.count),
              column < starts[index] + widths[index],
              TerminalWrappedLink.isLinkCharacter(characters[index]) else { return nil }
        var lower = index, upper = index + 1
        while lower > 0, TerminalWrappedLink.isLinkCharacter(characters[lower - 1]) { lower -= 1 }
        while upper < characters.count, TerminalWrappedLink.isLinkCharacter(characters[upper]) { upper += 1 }
        return Word(characters: lower..<upper)
    }

    /// The row's first word after indentation and frame characters.
    var firstWord: Word? {
        guard let index = characters.firstIndex(where: { !$0.isWhitespace && !TerminalWrappedLink.isFrameCharacter($0) }),
              TerminalWrappedLink.isLinkCharacter(characters[index]) else { return nil }
        return word(at: starts[index])
    }

    /// The row's last word before trailing spaces and frame characters.
    var lastWord: Word? {
        guard let index = characters.lastIndex(where: { !$0.isWhitespace && !TerminalWrappedLink.isFrameCharacter($0) }),
              TerminalWrappedLink.isLinkCharacter(characters[index]) else { return nil }
        return word(at: starts[index])
    }

    /// Whether `word`, the row's last, was broken by the program and goes on as `next`
    /// on the next row: it ends at the row's last cell, or right before a frame border, or
    /// within the edge slack when `next` carries URL punctuation. A URL that ends a few
    /// cells short of the edge, followed by prose, stays whole.
    func continues(_ word: Word, onto next: String) -> Bool {
        guard !word.characters.isEmpty else { return false }
        let end = endColumn(ofCharacter: word.characters.upperBound - 1)
        if end >= columns - 1 { return true }
        // The row's outer frame border after at most one space: `… url │` with the `│` the row's
        // last character near the edge. A table's column border (`│ url │ next`) is not one.
        let after = characters[word.characters.upperBound...].drop(while: { $0 == " " })
        let gap = characters[word.characters.upperBound...].prefix(while: { $0 == " " }).count
        if gap <= 1, let border = after.first, TerminalWrappedLink.isFrameCharacter(border),
           after.dropFirst().allSatisfy(\.isWhitespace),
           endColumn(ofCharacter: characters.count - after.count) >= columns - 1 - TerminalWrappedLink.edgeSlack {
            return true
        }
        return end >= columns - 1 - TerminalWrappedLink.edgeSlack && next.contains { TerminalWrappedLink.continuationMarks.contains($0) }
    }

    func text(_ word: Word) -> String { String(characters[word.characters]) }

    func column(ofCharacter index: Int) -> Int { starts[index] }

    func endColumn(ofCharacter index: Int) -> Int { starts[index] + widths[index] - 1 }

    /// The character offset of `column` inside `word`.
    func characterOffset(of column: Int, in word: Word) -> Int {
        let index = indexAtOrBefore(column, in: word.characters) ?? word.characters.lowerBound
        return index - word.characters.lowerBound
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
