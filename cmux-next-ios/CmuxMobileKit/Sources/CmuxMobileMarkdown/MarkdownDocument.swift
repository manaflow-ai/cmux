import Foundation

/// A markdown document split into top-level blocks. Transcript prose renders
/// block by block natively (SPEC 6.3); inline syntax inside a block goes
/// through `AttributedString(markdown:)`. Parsing is line based and cheap, so
/// the streaming tail block can re-parse every tick.
public struct MarkdownDocument: Hashable, Sendable {
    public var blocks: [MarkdownBlock]

    public init(blocks: [MarkdownBlock]) {
        self.blocks = blocks
    }

    public init(parsing text: String) {
        self.blocks = MarkdownParser(text: text).parse()
    }

    /// True when a block needs the web renderer (display math, or a paragraph with inline `$...$`).
    public var needsWebRenderer: Bool {
        blocks.contains { $0.kind.needsWebRenderer }
    }
}

public struct MarkdownBlock: Hashable, Sendable, Identifiable {
    /// Stable for a given position: the streaming tail keeps its id while it grows.
    public var id: Int
    public var kind: Kind

    public init(id: Int, kind: Kind) {
        self.id = id
        self.kind = kind
    }

    public enum Kind: Hashable, Sendable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case list(MarkdownList)
        case code(language: String?, code: String, isClosed: Bool)
        case table(MarkdownTable)
        case quote(String)
        case math(String)
        case rule

        public var needsWebRenderer: Bool {
            switch self {
            case .math: true
            case .paragraph(let text): MarkdownInlineMath.contains(text)
            default: false
            }
        }
    }
}

public struct MarkdownList: Hashable, Sendable {
    public struct Item: Hashable, Sendable {
        public var text: String
        public var depth: Int
        public var ordinal: Int?
        public var checked: Bool?

        public init(text: String, depth: Int, ordinal: Int?, checked: Bool?) {
            self.text = text
            self.depth = depth
            self.ordinal = ordinal
            self.checked = checked
        }
    }

    public var items: [Item]

    public init(items: [Item]) {
        self.items = items
    }
}

public struct MarkdownTable: Hashable, Sendable {
    public enum Alignment: Hashable, Sendable { case leading, center, trailing }

    public var header: [String]
    public var alignments: [Alignment]
    public var rows: [[String]]

    public init(header: [String], alignments: [Alignment], rows: [[String]]) {
        self.header = header
        self.alignments = alignments
        self.rows = rows
    }

    public var columnCount: Int { max(header.count, rows.map(\.count).max() ?? 0) }

    /// Plain text with tab-separated cells (Copy).
    public var plainText: String {
        ([header] + rows).map { $0.joined(separator: "\t") }.joined(separator: "\n")
    }
}

/// Detects `$...$` / `\(...\)` inline math without tripping on prices ("$5 and $6") or shell text.
///
/// The web renderer's inline math (`Resources/web/render.js` `mathInline`, `isTex`) takes a span by the same
/// rule, so a block that goes to the web renderer for another reason draws the same text the native path would.
/// Shell lines are the common false match (an acpmux notice's command: `W=$PWD; F=cmux-tui/crates/...; S=$(mktemp
/// -d)` drew as italic math): a span with no backslash is TeX only when it reads like a formula, not a command.
struct MarkdownInlineMath {
    static func contains(_ text: String) -> Bool {
        // Math needs a `$` or a backslash: prose without either (nearly all of it) is one scan of
        // its bytes. As an array of characters, a long paragraph took 100 ms and more a time.
        let dollar = MarkdownScan.has(text, UInt8(ascii: "$"))
        if !dollar, !MarkdownScan.has(text, UInt8(ascii: "\\")) { return false }
        if text.contains("\\(") && text.contains("\\)") { return true }
        guard dollar else { return false }
        return text.utf8.withContiguousStorageIfAvailable { scan($0) } ?? scan(Array(text.utf8)[...])
    }

    private static let dollar = UInt8(ascii: "$"), tick = UInt8(ascii: "`"), newline = UInt8(ascii: "\n")

    /// Each `$` in turn outside code spans, with the bytes beside it and the next `$` on its line.
    private static func scan<C: RandomAccessCollection>(_ bytes: C) -> Bool where C.Element == UInt8, C.Index == Int {
        var at = bytes.startIndex
        let end = bytes.endIndex
        while at < end {
            let byte = bytes[at]
            if byte == tick {
                // A code span: its text is never math (marked takes the span before any extension does).
                var run = 0
                while at < end, bytes[at] == tick { run += 1; at += 1 }
                var look = at
                while look < end {
                    if bytes[look] == tick {
                        var closing = 0
                        while look < end, bytes[look] == tick { closing += 1; look += 1 }
                        if closing == run { at = look; break }
                    } else {
                        look += 1
                    }
                }
                continue
            }
            guard byte == dollar else { at += 1; continue }
            let open = at
            at += 1
            if open > bytes.startIndex {
                let before = bytes[open - 1]
                if before == UInt8(ascii: "\\") || before == dollar || isWord(before) { continue }
            }
            guard at < end, !isSpace(bytes[at]), bytes[at] != dollar else { continue }
            var close = at
            while close < end, bytes[close] != dollar, bytes[close] != newline { close += 1 }
            guard close < end, bytes[close] == dollar, !isSpace(bytes[close - 1]) else { continue }
            if close + 1 < end, isWord(bytes[close + 1]) || [dollar, UInt8(ascii: "("), UInt8(ascii: "{")].contains(bytes[close + 1]) { continue }
            if isTex(bytes[at..<close]) { return true }
        }
        return false
    }

    /// Whether a `$...$` span's text reads as a formula. With a backslash (a TeX command) it does. Without one it
    /// does not when it holds shell syntax (`;`, `&&`, `||`, quotes, backticks), starts with a SHOUTY variable
    /// (`$PWD`, `$HOME/...`), is a path (two `/`), or runs past 80 bytes (a formula that long names a command).
    static func isTex<C: Collection>(_ span: C) -> Bool where C.Element == UInt8 {
        if span.contains(UInt8(ascii: "\\")) { return true }
        if span.count > 80 { return false }
        var slashes = 0
        var previous: UInt8 = 0
        for byte in span {
            switch byte {
            case UInt8(ascii: ";"), UInt8(ascii: "\""), UInt8(ascii: "`"): return false
            case UInt8(ascii: "&") where previous == UInt8(ascii: "&"): return false
            case UInt8(ascii: "|") where previous == UInt8(ascii: "|"): return false
            case UInt8(ascii: "/"): slashes += 1
            default: break
            }
            previous = byte
        }
        if slashes >= 2 { return false }
        // A shell variable: three or more capitals or underscores first ($PWD, $HOME/x, $CARGO_HOME), not
        // a formula's capital and subscript ($A_1$, $X_t$, $AB$).
        var caps = 0
        for byte in span {
            guard (byte >= UInt8(ascii: "A") && byte <= UInt8(ascii: "Z")) || byte == UInt8(ascii: "_") else { break }
            caps += 1
        }
        return caps < 3
    }

    private static func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
    /// A letter or a digit; any byte of a non-ASCII character counts as one (as `Character.isLetter` did for most).
    private static func isWord(_ byte: UInt8) -> Bool {
        (byte >= 0x30 && byte <= 0x39) || (byte >= 0x41 && byte <= 0x5A) || (byte >= 0x61 && byte <= 0x7A) || byte >= 0x80
    }
}

struct MarkdownParser {
    let lines: [Substring]

    init(text: String) {
        // By bytes where no carriage return is in the text (a `\r\n` is one character, which a
        // split by characters keeps whole): the same lines, without reading every character.
        if MarkdownScan.has(text, 13) {
            self.lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        } else {
            self.lines = text.utf8.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).map { Substring($0) }
        }
    }

    /// `text` without the spaces and tabs at its ends, as `trimmingCharacters(in: .whitespaces)`
    /// gives it: read from its bytes when the text starts and ends in ASCII (a line of a code
    /// block is trimmed once for every stretch of the answer that streams in).
    static func trim(_ text: Substring) -> String {
        let utf8 = text.utf8
        var start = utf8.startIndex
        var end = utf8.endIndex
        while start < end, utf8[start] == 0x20 || utf8[start] == 0x09 { start = utf8.index(after: start) }
        while start < end {
            let last = utf8.index(before: end)
            guard utf8[last] == 0x20 || utf8[last] == 0x09 else { break }
            end = last
        }
        if start == end { return "" }
        if utf8[start] < 0x80, utf8[utf8.index(before: end)] < 0x80 { return String(text[start..<end]) }
        return text.trimmingCharacters(in: .whitespaces)
    }

    static func trim(_ text: String) -> String { trim(text[...]) }

    /// The line's first byte after its leading spaces and tabs (nil: none).
    private static func firstByte(_ line: Substring) -> UInt8? {
        line.utf8.first { $0 != 0x20 && $0 != 0x09 }
    }

    func parse() -> [MarkdownBlock] {
        parseWithStarts().blocks
    }

    /// The blocks and the line each one starts on.
    func parseWithStarts() -> (blocks: [MarkdownBlock], starts: [Int]) {
        var blocks: [MarkdownBlock] = []
        var starts: [Int] = []
        var index = 0
        var blockStart = 0
        func append(_ kind: MarkdownBlock.Kind) {
            blocks.append(MarkdownBlock(id: blocks.count, kind: kind))
            starts.append(blockStart)
        }
        while index < lines.count {
            let line = lines[index]
            let trimmed = Self.trim(line)
            if trimmed.isEmpty {
                index += 1
                continue
            }
            blockStart = index
            // Fenced code.
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                let fence = String(trimmed.prefix(3))
                let language = Self.trim(trimmed.dropFirst(3))
                var body: [Substring] = []
                index += 1
                var closed = false
                let fenceByte = fence.utf8.first
                while index < lines.count {
                    // A closing fence starts with the fence's own character (or with white space
                    // that is not ASCII, which the trim reads): no other line is trimmed.
                    let first = Self.firstByte(lines[index])
                    if first == fenceByte || (first ?? 0) >= 0x80, Self.trim(lines[index]).hasPrefix(fence) {
                        closed = true
                        index += 1
                        break
                    }
                    body.append(lines[index])
                    index += 1
                }
                append(.code(language: language.isEmpty ? nil : language, code: body.joined(separator: "\n"), isClosed: closed))
                continue
            }
            // Display math.
            if trimmed.hasPrefix("$$") || trimmed.hasPrefix("\\[") {
                let close = trimmed.hasPrefix("$$") ? "$$" : "\\]"
                var tex = String(trimmed.dropFirst(2))
                if tex.hasSuffix(close), tex.count >= 2 {
                    tex.removeLast(2)
                    append(.math(Self.trim(tex)))
                    index += 1
                    continue
                }
                var body: [String] = tex.isEmpty ? [] : [tex]
                var closed = false
                index += 1
                while index < lines.count {
                    let current = Self.trim(lines[index])
                    index += 1
                    if current.hasSuffix(close) {
                        let rest = String(current.dropLast(2))
                        if !rest.isEmpty { body.append(rest) }
                        closed = true
                        break
                    }
                    body.append(current)
                }
                // A display block still streaming in shows as TeX source until it closes.
                append(closed ? .math(body.joined(separator: "\n")) : .code(language: "tex", code: body.joined(separator: "\n"), isClosed: false))
                continue
            }
            // Headings.
            if let heading = Self.heading(trimmed) {
                append(.heading(level: heading.level, text: heading.text))
                index += 1
                continue
            }
            // Rule.
            if Self.isRule(trimmed) {
                append(.rule)
                index += 1
                continue
            }
            // Table: a pipe row followed by a delimiter row with as many cells.
            if index + 1 < lines.count, Self.startsTable(trimmed, delimiter: lines[index + 1]) {
                let header = Self.cells(trimmed)
                let alignments = Self.cells(Self.trim(lines[index + 1])).map(Self.alignment)
                var rows: [[String]] = []
                index += 2
                while index < lines.count {
                    let row = Self.trim(lines[index])
                    guard !row.isEmpty, row.contains("|") else { break }
                    rows.append(Self.cells(row))
                    index += 1
                }
                append(.table(MarkdownTable(header: header, alignments: alignments, rows: rows)))
                continue
            }
            // Blockquote.
            if trimmed.hasPrefix(">") {
                var body: [String] = []
                while index < lines.count {
                    let current = Self.trim(lines[index])
                    guard current.hasPrefix(">") else { break }
                    body.append(Self.trim(String(current.dropFirst())))
                    index += 1
                }
                append(.quote(body.joined(separator: "\n")))
                continue
            }
            // Lists.
            if Self.listItem(line) != nil {
                var items: [MarkdownList.Item] = []
                while index < lines.count {
                    let current = lines[index]
                    if let item = Self.listItem(current) {
                        items.append(item)
                        index += 1
                    } else if !Self.trim(current).isEmpty,
                              current.first == " " || current.first == "\t", !items.isEmpty {
                        // Continuation line of the previous item.
                        items[items.count - 1].text += " " + Self.trim(current)
                        index += 1
                    } else {
                        break
                    }
                }
                append(.list(MarkdownList(items: items)))
                continue
            }
            // Paragraph: until a blank line or another block starts.
            var body: [String] = []
            while index < lines.count {
                let current = lines[index]
                let currentTrimmed = Self.trim(current)
                if currentTrimmed.isEmpty { break }
                if !body.isEmpty, Self.startsBlock(currentTrimmed, raw: current) { break }
                // GFM lets a table interrupt a paragraph: a table right under a bold line is a table
                // (Leo 2026-11-08: "whoa table broke rendering here?"), as the web transcript reads it.
                if !body.isEmpty, index + 1 < lines.count, lines[index + 1].contains("|"),
                   Self.startsTable(currentTrimmed, delimiter: lines[index + 1]) { break }
                body.append(currentTrimmed)
                index += 1
            }
            append(.paragraph(body.joined(separator: "\n")))
        }
        return (blocks, starts)
    }

    private static func startsBlock(_ trimmed: String, raw: Substring) -> Bool {
        trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") || trimmed.hasPrefix("$$") || trimmed.hasPrefix(">")
            || heading(trimmed) != nil || isRule(trimmed) || listItem(raw) != nil
    }

    static func heading(_ line: String) -> (level: Int, text: String)? {
        let hashes = line.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes), line.dropFirst(hashes).first == " " else { return nil }
        return (hashes, line.dropFirst(hashes + 1).trimmingCharacters(in: .whitespaces))
    }

    static func isRule(_ line: String) -> Bool {
        let compact = line.replacingOccurrences(of: " ", with: "")
        guard compact.count >= 3, let first = compact.first, "-*_".contains(first) else { return false }
        return compact.allSatisfy { $0 == first }
    }

    /// A pipe row over a delimiter row with as many cells, as GFM reads a table's start.
    static func startsTable(_ trimmed: String, delimiter: Substring) -> Bool {
        trimmed.contains("|") && isTableDelimiter(delimiter)
            && cells(trimmed).count == cells(Self.trim(delimiter)).count
    }

    static func isTableDelimiter(_ line: Substring) -> Bool {
        let trimmed = Self.trim(line)
        guard trimmed.contains("-"), trimmed.contains("|") || trimmed.hasPrefix(":") else { return false }
        return trimmed.allSatisfy { "|-: ".contains($0) }
    }

    static func cells(_ row: String) -> [String] {
        // No inline code and no escape (most rows): the row's bytes split at each pipe. A table
        // that streams in is read again from its first row for every stretch of text.
        if !MarkdownScan.has(row, UInt8(ascii: "`")), !MarkdownScan.has(row, UInt8(ascii: "\\")) {
            var bytes = row.utf8[...]
            if bytes.first == UInt8(ascii: "|") { bytes = bytes.dropFirst() }
            if bytes.last == UInt8(ascii: "|") { bytes = bytes.dropLast() }
            return bytes.split(separator: UInt8(ascii: "|"), omittingEmptySubsequences: false).map { trim(Substring($0)) }
        }
        var row = row
        if row.hasPrefix("|") { row.removeFirst() }
        if row.hasSuffix("|") { row.removeLast() }
        // Split on pipes that are not escaped and not inside inline code.
        var cells: [String] = []
        var current = ""
        var inCode = false
        var previous: Character?
        for character in row {
            if character == "`" { inCode.toggle() }
            if character == "|", !inCode, previous != "\\" {
                cells.append(Self.trim(current))
                current = ""
            } else {
                current.append(character)
            }
            previous = character
        }
        cells.append(Self.trim(current))
        return cells.map { $0.replacingOccurrences(of: "\\|", with: "|") }
    }

    static func alignment(_ cell: String) -> MarkdownTable.Alignment {
        switch (cell.hasPrefix(":"), cell.hasSuffix(":")) {
        case (true, true): .center
        case (false, true): .trailing
        default: .leading
        }
    }

    static func listItem(_ raw: Substring) -> MarkdownList.Item? {
        let indent = raw.prefix { $0 == " " || $0 == "\t" }.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
        let line = raw.dropFirst(raw.prefix { $0 == " " || $0 == "\t" }.count)
        var ordinal: Int?
        var rest: Substring
        if let marker = line.first, "-*+".contains(marker), line.dropFirst().first == " " {
            rest = line.dropFirst(2)
        } else {
            let digits = line.prefix { $0.isNumber }
            guard !digits.isEmpty, digits.count < 4 else { return nil }
            let after = line.dropFirst(digits.count)
            guard let punctuation = after.first, punctuation == "." || punctuation == ")", after.dropFirst().first == " " else { return nil }
            ordinal = Int(digits)
            rest = after.dropFirst(2)
        }
        var checked: Bool?
        if rest.hasPrefix("[ ] ") {
            checked = false
            rest = rest.dropFirst(4)
        } else if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
            checked = true
            rest = rest.dropFirst(4)
        }
        return MarkdownList.Item(text: String(rest), depth: indent / 2, ordinal: ordinal, checked: checked)
    }
}
