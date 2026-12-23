import Foundation

/// What a block draws. A block is the unit of layout, virtualization and caching: a paragraph, a heading, one list
/// item, one quote, one table, one line of a code fence, tool output or diff, a tool header, an image or a rule.
/// Code, tool output and diffs are one block per line so a 200,000-line fence lays out only the lines on screen.
public enum BlockKind: UInt8, Sendable {
    case paragraph, heading, listItem, quote, table, rule
    case codeLine, toolHeader, toolLine, toolMore, diffLine, image
}

public struct BlockFlags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    /// The item's first block (it carries the gap above the item and the top of its card).
    public static let firstInItem = BlockFlags(rawValue: 1)
    /// The item's last block (the bottom of its card).
    public static let lastInItem = BlockFlags(rawValue: 2)
    /// A code fence's first line (top padding, rounded top corners).
    public static let firstInGroup = BlockFlags(rawValue: 4)
    /// A code fence's last line.
    public static let lastInGroup = BlockFlags(rawValue: 8)
    /// An ordered list item.
    public static let ordered = BlockFlags(rawValue: 16)
    /// A list item a deeper list item follows directly: the nested list sits inside it (no gap between them).
    public static let opensList = BlockFlags(rawValue: 32)
    /// A prompt not written in Markdown (``PromptMarkdown``): its text as typed, one block, line breaks kept and no
    /// inline syntax read, as the web pane's `cv-user__typed` span draws it.
    public static let literal = BlockFlags(rawValue: 64)
    /// A line of a diagram: a fence with no tag that holds a box-drawing character (`codeShape.ts` `isDiagram`).
    public static let diagram = BlockFlags(rawValue: 128)
}

/// One block: a byte range of its item's text and how to draw it. 24 bytes, so a million blocks are 24 MB.
public struct Block: Sendable {
    public var item: Int32
    public var kind: BlockKind
    public var flags: BlockFlags
    /// Heading level, list depth, the code fence's language (`CodeLanguage`), or what a diff line is (``PatchLine``).
    public var meta: UInt16
    public var start: Int32
    public var end: Int32
    /// Code lines: the byte offset of the fence's opening line (the scan resumes there). `toolMore`: the lines
    /// folded away. A diff line: its number (``PatchLine/number``).
    public var extra: Int32

    public init(item: Int32, kind: BlockKind, flags: BlockFlags = [], meta: UInt16 = 0, start: Int32, end: Int32,
                extra: Int32 = 0) {
        self.item = item; self.kind = kind; self.flags = flags; self.meta = meta
        self.start = start; self.end = end; self.extra = extra
    }
}

public enum CodeLanguage: UInt16, Sendable {
    /// `plain`: no tag, or `text`. `other`: a tag with no colours here.
    case plain, rust, swift, typescript, python, shell, json, go, c, diff, other

    init(tag: ArraySlice<UInt8>) {
        let typed = String(decoding: tag, as: UTF8.self)
        switch typed.isEmpty || typed == "text" || typed == "txt" ? "" : typed.lowercased() {
        case "": self = .plain
        case "rust", "rs": self = .rust
        case "swift": self = .swift
        case "ts", "typescript", "tsx", "js", "javascript", "jsx": self = .typescript
        case "python", "py": self = .python
        case "sh", "bash", "zsh", "shell", "console": self = .shell
        case "json": self = .json
        case "go": self = .go
        case "c", "cpp", "c++", "h", "objc", "zig": self = .c
        case "diff": self = .diff
        default: self = .other
        }
    }
}

/// Splits an item's text into blocks with one pass over its bytes (memchr for line ends). The scan can start at
/// any block's start with the state that held there, so a streamed item re-scans only its tail.
enum BlockScanner {
    struct FenceState {
        var marker: UInt8
        var length: Int
        var language: CodeLanguage
        var openOffset: Int
        /// A line of it holds a box-drawing character, and it has no tag.
        var diagram = false
    }

    /// Blocks of `item` from byte `from` to the end. `fence` is the open fence `from` is inside, if any. `trims`: a
    /// closed fence's last line is left out when it is empty (``TranscriptPresenter/trimsFences``).
    static func scan(item: TranscriptItem, itemIndex: Int32, from: Int, fence startFence: FenceState?,
                     foldLines: Int, trims: Bool = false, into blocks: inout [Block]) {
        if let leaves = item.leaves {
            // A call's Markdown stands under the call's own row, as its lines do.
            if item.kind == .tool { blocks.append(Block(item: itemIndex, kind: .toolHeader, start: 0, end: 0)) }
            return scan(leaves, item.text, itemIndex: itemIndex, from: 0, into: &blocks)
        }
        switch item.kind {
        case .image:
            blocks.append(Block(item: itemIndex, kind: .image, start: 0, end: Int32(item.text.count)))
            return
        case .tool, .diff:
            scanLines(item: item, itemIndex: itemIndex, foldLines: item.kind == .tool ? foldLines : Int.max,
                      into: &blocks)
            return
        case .text where item.role == .user && !PromptMarkdown.isMarkdown(item.text):
            var end = item.text.count
            while end > 0, [9, 10, 13, 32].contains(item.text[end - 1]) { end -= 1 }
            if end > 0 { blocks.append(Block(item: itemIndex, kind: .paragraph, flags: .literal, start: 0, end: Int32(end))) }
            return
        case .text, .thought:
            break
        }
        item.text.withUnsafeBufferPointer { buffer in
            scanMarkdown(buffer, itemIndex: itemIndex, from: from, fence: startFence, trims: trims, into: &blocks)
        }
    }

    private static func scanLines(item: TranscriptItem, itemIndex: Int32, foldLines: Int, into blocks: inout [Block]) {
        blocks.append(Block(item: itemIndex, kind: .toolHeader, start: 0, end: 0))
        if item.kind == .diff {
            var first = true
            item.text.withUnsafeBufferPointer { buffer in
                PatchLine.read(buffer) { range, line in
                    blocks.append(Block(item: itemIndex, kind: .diffLine, flags: first ? .firstInGroup : [], meta: line.meta,
                                        start: Int32(range.lowerBound), end: Int32(range.upperBound), extra: Int32(line.number)))
                    first = false
                    return true
                }
            }
            return
        }
        var emitted = 0
        var folded = 0
        item.text.withUnsafeBufferPointer { buffer in
            var offset = 0
            let count = buffer.count
            while offset < count {
                let end = lineEnd(buffer, from: offset)
                if emitted < foldLines {
                    // The first line is marked: a layout snapshot rebases every line's `start` to 0.
                    blocks.append(Block(item: itemIndex, kind: .toolLine, flags: emitted == 0 ? .firstInGroup : [],
                                        start: Int32(offset), end: Int32(end)))
                    emitted += 1
                } else {
                    folded += 1
                }
                offset = end + 1
            }
        }
        if folded > 0 {
            blocks.append(Block(item: itemIndex, kind: .toolMore, start: 0, end: 0, extra: Int32(folded)))
        }
    }

    @inline(__always)
    static func lineEnd(_ buffer: UnsafeBufferPointer<UInt8>, from offset: Int) -> Int {
        guard offset < buffer.count, let base = buffer.baseAddress else { return buffer.count }
        if let hit = memchr(base + offset, 10, buffer.count - offset) {
            return UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
        }
        return buffer.count
    }

    private static func isBlank(_ buffer: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Bool {
        var i = start
        while i < end {
            let c = buffer[i]
            if c != 32, c != 9, c != 13 { return false }
            i += 1
        }
        return true
    }

    private static func indentWidth(_ buffer: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Int {
        var i = start
        while i < end, buffer[i] == 32 || buffer[i] == 9 { i += 1 }
        return i - start
    }

    /// The fence a line opens or closes: its marker character and run length (```` ``` ```` or `~~~`, 3 or more).
    private static func fenceRun(_ buffer: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> (UInt8, Int, Int)? {
        let indent = indentWidth(buffer, start, end)
        guard indent < 4 else { return nil }
        let first = start + indent
        guard first < end else { return nil }
        let marker = buffer[first]
        guard marker == UInt8(ascii: "`") || marker == UInt8(ascii: "~") else { return nil }
        var i = first
        while i < end, buffer[i] == marker { i += 1 }
        let length = i - first
        return length >= 3 ? (marker, length, i) : nil
    }

    static func isEmptyCodeLine(_ block: Block) -> Bool { block.kind == .codeLine && block.start == block.end }

    enum LineClass { case blank, fence, heading(Int), rule, listItem(depth: Int, ordered: Bool), quote, table, text }

    private static func classify(_ buffer: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> LineClass {
        if isBlank(buffer, start, end) { return .blank }
        let indent = indentWidth(buffer, start, end)
        let first = start + indent
        let c = buffer[first]
        switch c {
        case UInt8(ascii: "`"), UInt8(ascii: "~"):
            if fenceRun(buffer, start, end) != nil { return .fence }
        case UInt8(ascii: "#") where indent < 4:
            var level = 0
            var i = first
            while i < end, buffer[i] == UInt8(ascii: "#"), level < 7 { level += 1; i += 1 }
            if level <= 6, i == end || buffer[i] == 32 { return .heading(level) }
        case UInt8(ascii: ">") where indent < 4:
            return .quote
        case UInt8(ascii: "|"):
            return .table
        case UInt8(ascii: "-"), UInt8(ascii: "*"), UInt8(ascii: "+"), UInt8(ascii: "_"):
            if c != UInt8(ascii: "+"), isRule(buffer, first, end, c) { return .rule }
            if c != UInt8(ascii: "_"), first + 1 < end, buffer[first + 1] == 32 {
                return .listItem(depth: indent / 2, ordered: false)
            }
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            var i = first
            while i < end, i - first < 9, buffer[i] >= 48, buffer[i] <= 57 { i += 1 }
            if i + 1 < end, buffer[i] == UInt8(ascii: ".") || buffer[i] == UInt8(ascii: ")"), buffer[i + 1] == 32 {
                return .listItem(depth: indent / 2, ordered: true)
            }
        default:
            break
        }
        return .text
    }

    private static func isRule(_ buffer: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ marker: UInt8) -> Bool {
        var count = 0
        var i = start
        while i < end {
            let c = buffer[i]
            if c == marker { count += 1 } else if c != 32, c != 9, c != 13 { return false }
            i += 1
        }
        return count >= 3
    }

    private static func scanMarkdown(_ buffer: UnsafeBufferPointer<UInt8>, itemIndex: Int32, from: Int,
                                     fence startFence: FenceState?, trims: Bool, into blocks: inout [Block]) {
        let count = buffer.count
        var offset = from
        var fence = startFence
        var fenceFirstLine = true
        /// The open fence turned out a diagram: its lines so far are its lines too.
        func markDiagram(_ open: Int) {
            for index in blocks.indices.reversed() {
                let block = blocks[index]
                guard block.kind == .codeLine, block.item == itemIndex, Int(block.extra) == open,
                      !block.flags.contains(.diagram) else { return }
                blocks[index].flags.insert(.diagram)
            }
        }
        // An open paragraph, quote or table: its kind and start; it ends at a blank line or another kind.
        var openKind: BlockKind?
        var openStart = 0
        var openEnd = 0

        func closeOpen() {
            if let kind = openKind {
                // A table's place names its sideways box, so two of one message scroll apart.
                blocks.append(Block(item: itemIndex, kind: kind, start: Int32(openStart), end: Int32(openEnd),
                                    extra: kind == .table ? Int32(openStart) : 0))
                openKind = nil
            }
        }

        if let open = fence {
            // Resuming inside a fence: it already has lines when the block before is one of them.
            fenceFirstLine = !(blocks.last.map {
                $0.kind == .codeLine && $0.item == itemIndex && Int($0.extra) == open.openOffset
            } ?? false)
        }

        while offset < count {
            let end = lineEnd(buffer, from: offset)
            defer { offset = end + 1 }

            if let open = fence {
                if let run = fenceRun(buffer, offset, end), run.0 == open.marker, run.1 >= open.length,
                   isBlank(buffer, run.2, end) {
                    if trims, let last = blocks.last, isEmptyCodeLine(last), last.item == itemIndex,
                       Int(last.extra) == open.openOffset, last.flags.isDisjoint(with: [.firstInGroup, .diagram]) {
                        blocks.removeLast()
                    }
                    if var last = blocks.last, last.kind == .codeLine, last.item == itemIndex {
                        last.flags.insert(.lastInGroup)
                        blocks[blocks.count - 1] = last
                    }
                    fence = nil
                    continue
                }
                if open.language == .plain, !open.diagram, drawsBoxes(buffer, offset, end) {
                    fence?.diagram = true
                    markDiagram(open.openOffset)
                }
                var flags: BlockFlags = fence?.diagram == true ? .diagram : []
                if fenceFirstLine { flags.insert(.firstInGroup); fenceFirstLine = false }
                blocks.append(Block(item: itemIndex, kind: .codeLine, flags: flags, meta: open.language.rawValue,
                                    start: Int32(offset), end: Int32(end), extra: Int32(open.openOffset)))
                continue
            }

            let lineClass = classify(buffer, offset, end)
            switch lineClass {
            case .blank:
                closeOpen()
            case .fence:
                closeOpen()
                if let run = fenceRun(buffer, offset, end) {
                    let language = CodeLanguage(tag: ArraySlice(buffer[tag(buffer, from: run.2, to: end, stopping: UInt8(ascii: "{"))]))
                    fence = FenceState(marker: run.0, length: run.1, language: language, openOffset: offset)
                    fenceFirstLine = true
                }
            case .heading(let level):
                closeOpen()
                blocks.append(Block(item: itemIndex, kind: .heading, meta: UInt16(level), start: Int32(offset),
                                    end: Int32(end)))
            // A rule never interrupts a paragraph (markdownModel.ts: only a list item, heading, fence, quote or
            // table does): "text" then "---" is one paragraph of two lines, as the web pane draws it.
            case .rule where openKind == .paragraph:
                openEnd = end
            case .rule:
                closeOpen()
                blocks.append(Block(item: itemIndex, kind: .rule, start: Int32(offset), end: Int32(end)))
            case .listItem(let depth, let ordered):
                closeOpen()
                if let last = blocks.last, last.kind == .listItem, last.item == itemIndex, Int(last.end) == offset - 1,
                   Int(last.meta) < depth {
                    blocks[blocks.count - 1].flags.insert(.opensList)
                }
                // A list item is its own block; indented lines under it extend it (the `.text` case).
                blocks.append(Block(item: itemIndex, kind: .listItem, flags: ordered ? .ordered : [],
                                    meta: UInt16(min(depth, 6)), start: Int32(offset), end: Int32(end)))
            case .quote:
                if openKind != .quote { closeOpen(); openKind = .quote; openStart = offset }
                openEnd = end
            case .table:
                if openKind != .table { closeOpen(); openKind = .table; openStart = offset }
                openEnd = end
            case .text:
                if openKind == .paragraph {
                    openEnd = end
                } else if let last = blocks.last, last.kind == .listItem, last.item == itemIndex, openKind == nil,
                          Int(last.end) == offset - 1, indentWidth(buffer, offset, end) >= 2 {
                    // An indented line right under a list item continues it.
                    blocks[blocks.count - 1].end = Int32(end)
                } else {
                    closeOpen()
                    openKind = .paragraph
                    openStart = offset
                    openEnd = end
                }
            }
        }
        closeOpen()
        if fence != nil, var last = blocks.last, last.kind == .codeLine, last.item == itemIndex {
            // An unclosed fence (a stream mid-block) still draws its bottom edge; a resumed scan re-emits this line.
            last.flags.insert(.lastInGroup)
            blocks[blocks.count - 1] = last
        }
    }

    /// Where a re-scan of an item whose blocks end with `last` must start, and the fence state there.
    static func resumePoint(for last: Block, item: TranscriptItem) -> (offset: Int, fence: FenceState?) {
        guard last.kind == .codeLine else { return (Int(last.start), nil) }
        let open = Int(last.extra)
        return item.text.withUnsafeBufferPointer { buffer in
            let end = lineEnd(buffer, from: open)
            guard let run = fenceRun(buffer, open, end) else { return (Int(last.start), nil) }
            let language = CodeLanguage(tag: ArraySlice(buffer[tag(buffer, from: run.2, to: end, stopping: UInt8(ascii: "{"))]))
            return (Int(last.start), FenceState(marker: run.0, length: run.1, language: language, openOffset: open,
                                                diagram: last.flags.contains(.diagram)))
        }
    }

    /// The first word after a fence's marks.
    private static func tag(_ buffer: UnsafeBufferPointer<UInt8>, from: Int, to end: Int, stopping mark: UInt8) -> Range<Int> {
        var start = from
        while start < end, buffer[start] == 32 { start += 1 }
        var stop = start
        while stop < end, buffer[stop] != 32, buffer[stop] != 9, buffer[stop] != 13, buffer[stop] != mark { stop += 1 }
        return start..<stop
    }

    /// The tag of the fence that opens at `offset`, as typed (`markdownModel.ts`: up to a space or a backtick).
    static func fenceTag(_ text: [UInt8], at offset: Int) -> String {
        guard offset >= 0, offset < text.count else { return "" }
        return text.withUnsafeBufferPointer { buffer in
            let end = lineEnd(buffer, from: offset)
            guard let run = fenceRun(buffer, offset, end) else { return "" }
            return String(decoding: buffer[tag(buffer, from: run.2, to: end, stopping: UInt8(ascii: "`"))], as: UTF8.self)
        }
    }

    /// Whether a line holds a box-drawing character (U+2500 to U+257F: E2 94 80 to E2 95 BF).
    static func drawsBoxes(_ buffer: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int) -> Bool {
        guard let base = buffer.baseAddress else { return false }
        var at = start
        while at + 2 < end, let hit = memchr(base + at, 0xE2, end - at - 2) {
            let index = UnsafeRawPointer(base).distance(to: UnsafeRawPointer(hit))
            if buffer[index + 1] == 0x94 || buffer[index + 1] == 0x95 { return true }
            at = index + 1
        }
        return false
    }
}
