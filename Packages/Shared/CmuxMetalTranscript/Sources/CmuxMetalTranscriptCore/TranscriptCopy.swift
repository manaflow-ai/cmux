import CoreText
import Foundation

/// What Copy puts on the clipboard, by the web pane's rules, so a selection pastes the same from either view.
/// Markdown copy (the plain text as Markdown, clean HTML beside it) applies to:
/// - a selection inside one reply that touches no code card or tool output and is not inside one table
///   (selectionCopy.ts `selectionHtml`);
/// - a selection across messages that covers only message bodies (prompts and replies) and neither starts nor
///   ends inside a code card or table; a code card inside it copies whole as a fence
///   (transcriptSelectionCopy.ts).
/// Everything else is the page's own copy: the text as drawn, without the transcript's buttons ("Worked for",
/// a tool call's header), and HTML that keeps code monospaced. That covers a selection inside one prompt, one
/// that touches a tool call, a "Worked for" row, an image or a diff, and one that starts or ends in code.
/// A block selected whole copies its Markdown source as written; a block selected in part rebuilds its inline
/// formatting from the laid-out runs.
public struct TranscriptClipboard: Sendable, Equatable {
    public var plain: String
    public var html: String?
}

extension TranscriptSelection {
    public func clipboard(in document: TranscriptDocument) -> TranscriptClipboard {
        let lower = lower, upper = upper
        guard !isEmpty, lower.block < document.blockCount else { return TranscriptClipboard(plain: "", html: nil) }
        let last = min(upper.block, document.blockCount - 1)
        let blocks = document.blocks
        if !takesMarkdown(document, last: last) { return pageCopy(document, last: last) }
        var writer = CopyWriter(document: document)
        // Wide selections (Select All on a long chat) skip the HTML: it needs every block laid out.
        writer.wantsHTML = last - lower.block < 400
        var block = lower.block
        while block <= last {
            let kind = blocks[block].kind
            if document.isChrome(block: block) {
                block += 1
                continue
            }
            if CopyWriter.family(kind) != nil, document.items[Int(blocks[block].item)].leaves == nil {
                block = writer.group(from: block, through: last)
                continue
            }
            if let end = writer.leaves(from: block, through: last, lower: lower, upper: upper) {
                block = end
                continue
            }
            let length = (document.displayText(block) as NSString).length
            let from = block == lower.block ? min(lower.index, length) : 0
            let to = block == last ? min(upper.index, length) : length
            // Inside one list item the copy is its text alone, as the page's is (a range inside one `<li>` clones no
            // `<li>`; verifier on 558bb23: a double click on a bullet's word copied "- Transcript").
            let single = lower.block == last
            writer.block(block, from: from, to: to, whole: from == 0 && to == length && !(single && kind == .listItem),
                         prefix: !single)
            block += 1
        }
        return writer.finish()
    }

    /// Whether the web pane's Markdown copy takes this selection (else the page's own copy does).
    private func takesMarkdown(_ document: TranscriptDocument, last: Int) -> Bool {
        let blocks = document.blocks, items = document.items
        // An end on an action row counts from the nearest content on its side.
        var lowerBlock = lower.block, lastBlock = last
        while lowerBlock < lastBlock, document.isChrome(block: lowerBlock) { lowerBlock += 1 }
        while lastBlock > lowerBlock, document.isChrome(block: lastBlock) { lastBlock -= 1 }
        let first = blocks[lowerBlock], end = blocks[lastBlock]
        let firstItem = Int(first.item), lastItem = Int(end.item)
        if firstItem == lastItem {
            // One message: only a Markdown body (a reply's, a prompt's the page read), never a typed prompt; no code card
            // or tool output in it; not wholly inside one table.
            let item = items[firstItem]
            guard item.kind == .text, item.role != .user || item.leaves != nil else { return false }
            if (lowerBlock...lastBlock).contains(where: { CopyWriter.family(blocks[$0].kind) != nil }) { return false }
            return !(lowerBlock == lastBlock && first.kind == .table)
        }
        // Across messages: message bodies only (a tool call, "Worked for", an image or a diff between them is
        // page copy), and neither end inside a code card or a table.
        guard (firstItem...lastItem).allSatisfy({ items[$0].kind == .text || document.presenter.isChrome(items[$0]) })
        else { return false }
        for kind in [first.kind, end.kind] where kind == .codeLine || kind == .table { return false }
        return true
    }

    /// What a browser's own copy writes between two blocks (Chromium's text iterator, seen on the web pane): one
    /// newline at a block boundary; a blank line on leaving a `<p>` or heading, whatever rows the copy leaves out
    /// after it. A list item, a prompt drawn as typed (`.literal`, a span) and tool output (a `<pre>`) end with one
    /// newline, before a code card too (verifier on 5f1bf72: a list, then a card, had a blank line only in Metal) (verifier on 9fd0e4a: a Markdown prompt, then a "Worked for" row, then a reply copied
    /// with a blank line; a typed prompt or a Shell card's output with one newline).
    /// A table writes two more newlines before it and one after it (verifier on 558bb23: a paragraph, a table, then a
    /// code card copied as "height.\n\n\n\nstep\tms" and "ok\nPython").
    static func pageBreak(after previous: Block, before next: Block) -> String {
        if previous.kind == .table { return "\n" }
        let leavesParagraph = (previous.kind == .paragraph || previous.kind == .heading) && !previous.flags.contains(.literal)
        if next.kind == .table { return leavesParagraph ? "\n\n\n\n" : "\n\n\n" }
        return leavesParagraph ? "\n\n" : "\n"
    }

    /// The page's own copy: the selected text as drawn, leaving out what the web pane draws as buttons (a tool
    /// call's header, its "more" row), with HTML that keeps code, tool output and diffs monospaced.
    private func pageCopy(_ document: TranscriptDocument, last: Int) -> TranscriptClipboard {
        var plain = "", html = ""
        var previous: Block?
        // Rich HTML needs each block laid out: wide selections (Select All on a long chat) keep it plain.
        let richHTML = last - lower.block < 400
        for block in lower.block...last {
            let kind = document.blocks[block].kind
            if kind == .toolHeader || kind == .toolMore || document.isChrome(block: block) { continue }
            let text = document.displayText(block) as NSString
            // A block that draws no text (an action row, an image, a rule) adds no blank lines (text(in:)).
            if text.length == 0, !document.blocks[block].isLine { continue }
            let from = block == lower.block ? min(lower.index, text.length) : 0
            let to = block == last ? min(upper.index, text.length) : text.length
            let item = document.blocks[block].item
            if let previous { plain += Self.pageBreak(after: previous, before: document.blocks[block]) }
            previous = document.blocks[block]
            // A page's own copy writes a chip of an app link as the link too (chipCopy.ts).
            let rich = kind == .codeLine ? nil : document.richCopy(block..<(block + 1), lower: lower, upper: upper, last: last)
            var piece = to > from ? rich?.words ?? InlineRoom.words(text.substring(with: NSRange(location: from, length: to - from))) : ""
            if block != lower.block, let prefix = document.presenter.pageCopyPrefix(document.blocks[block],
                                                                         item: document.items[Int(item)]) {
                // The card's header row, then the code (verifier on cfda91f: React's page copy writes
                // "TypeScript", two blank lines, then the first line).
                piece = prefix + "\n\n\n" + piece
            }
            plain += piece
            if kind == .table {
                html += CopyWriter.tableHTML(piece)
            } else if CopyWriter.family(kind) != nil {
                html += "<pre style=\"font-family: ui-monospace, SFMono-Regular, Menlo, monospace; margin: 0\">\(CopyWriter.escape(piece))</pre>"
            } else if let rich {
                html += rich.html
            } else if richHTML {
                // As a browser's own copy does: the plain text is as drawn, the HTML keeps links, bold, italics and
                // inline code (verifier on 9916570: a copy across a "Worked for" row lost them).
                let spans = CopyWriter.spans(of: document.laidBlock(block).block, from: from, to: to,
                                             boldIsPlain: kind == .heading)
                html += "<p>\(spans.map(\.html).joined())</p>"
            } else {
                html += "<p>\(CopyWriter.escape(piece))</p>"
            }
        }
        return TranscriptClipboard(plain: plain, html: html.isEmpty ? nil : html)
    }
}

extension TranscriptDocument {
    /// The copy of the leaves of `blocks`, all of one item, cut where the selection starts and ends; nil when it has none.
    fileprivate func richCopy(_ range: Range<Int>, lower: TranscriptPosition, upper: TranscriptPosition, last: Int) -> RichCopy? {
        guard let first = range.first, let end = range.last, items[Int(blocks[first].item)].leaves != nil else { return nil }
        /// A place in a block's display text by the characters of its leaf's words: the room for icons and padding is none.
        func scalars(_ block: Int, _ index: Int) -> Int? {
            let text = displayText(block) as NSString
            guard blocks[block].kind != .codeLine, index < text.length else { return nil }
            return InlineRoom.words(text.substring(to: max(0, index))).unicodeScalars.count
        }
        let from = first == lower.block ? scalars(first, lower.index) ?? .max : 0, to = end == last ? scalars(end, upper.index) : nil
        return RichCopy(items[Int(blocks[first].item)], Int(blocks[first].extra)...Int(blocks[end].extra), from: from, to: to,
                        alone: first == lower.block && end == last)
    }
}

struct CopyWriter {
    let document: TranscriptDocument
    var wantsHTML = true
    private var markdown = ""
    private var html = ""
    private var previous: (item: Int32, kind: BlockKind)?
    private var openList: String?

    init(document: TranscriptDocument) { self.document = document }

    mutating func finish() -> TranscriptClipboard {
        closeList()
        return TranscriptClipboard(plain: markdown, html: wantsHTML ? html : nil)
    }

    private mutating func separate(_ item: Int32, _ kind: BlockKind) {
        if let previous {
            let tight = previous.item == item && previous.kind == .listItem && kind == .listItem
            markdown += tight ? "\n" : "\n\n"
        }
        previous = (item, kind)
        if kind != .listItem { closeList() }
    }

    /// Leaves (``TranscriptItem/leaves``) from block `start` on, as far as the selection goes in their message; nil when it has
    /// none. Returns the block after them.
    mutating func leaves(from start: Int, through last: Int, lower: TranscriptPosition, upper: TranscriptPosition) -> Int? {
        let index = Int(document.blocks[start].item)
        guard document.items[index].leaves != nil else { return nil }
        let end = min(last + 1, document.itemRange(ofItem: index).upperBound)
        guard let copy = document.richCopy(start..<end, lower: lower, upper: upper, last: last) else { return end }
        let alone = start == lower.block && end == last + 1, text = alone ? copy.plain : copy.markdown
        if !text.isEmpty { separate(Int32(index), .paragraph) }
        markdown += text
        if wantsHTML { html += copy.html }
        return end
    }

    private mutating func closeList() {
        if let openList { html += "</\(openList)>" }
        openList = nil
    }

    private func source(_ block: Block) -> String {
        let bytes = document.items[Int(block.item)].text
        let end = min(Int(block.end), bytes.count), start = min(Int(block.start), end)
        return String(decoding: bytes[start..<end], as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    /// One prose block, whole or in part.
    mutating func block(_ index: Int, from: Int, to: Int, whole: Bool, prefix: Bool) {
        let block = document.blocks[index]
        separate(block.item, block.kind)
        let laid = (whole && !wantsHTML) ? nil : document.laidBlock(index).block
        // A heading's bold is its level, not emphasis.
        let spans = laid.map { Self.spans(of: $0, from: from, to: to, boldIsPlain: block.kind == .heading) } ?? []
        if whole {
            markdown += source(block)
        } else {
            markdown += (prefix ? markdownPrefix(block, laid: laid) : "") + spans.map(\.markdown).joined()
        }
        guard wantsHTML else { return }
        let inline = spans.map(\.html).joined()
        switch block.kind {
        case .heading:
            let level = max(1, min(6, Int(block.meta)))
            html += prefix || whole ? "<h\(level)>\(inline)</h\(level)>" : inline
        case .listItem where !prefix && !whole:
            html += inline
        case .table:
            html += Self.tableHTML(laid.map { InlineRoom.words(($0.text as NSString).substring(with: NSRange(location: from, length: to - from))) } ?? "")
        case .listItem:
            let tag = block.flags.contains(.ordered) ? "ol" : "ul"
            if openList != tag { closeList(); html += "<\(tag)>"; openList = tag }
            html += "<li>\(inline)</li>"
        case .quote:
            html += "<blockquote><p>\(inline)</p></blockquote>"
        case .rule:
            html += "<hr>"
        default:
            html += prefix || whole ? "<p>\(inline)</p>" : inline
        }
    }

    /// A code fence, tool output or diff the selection touches: copied whole (the web pane copies a complete code
    /// card). Returns the block after the group.
    mutating func group(from start: Int, through last: Int) -> Int {
        let blocks = document.blocks
        let first = blocks[start]
        let family = Self.family(first.kind)
        func joins(_ index: Int) -> Bool { blocks[index].item == first.item && Self.family(blocks[index].kind) == family }
        let fenced = first.kind == .codeLine
        var begin = start
        while begin > 0, joins(begin - 1), !(fenced && blocks[begin].flags.contains(.firstInGroup)) { begin -= 1 }
        var end = start
        while end + 1 < blocks.count, joins(end + 1), !(fenced && blocks[end].flags.contains(.lastInGroup)) { end += 1 }
        separate(first.item, first.kind)
        let lines = (begin...end).map { source(blocks[$0]) }
        if first.kind == .codeLine {
            let fence = Self.fence(document.items[Int(first.item)], at: Int(first.extra))
            markdown += "\(fence.open)\n\(lines.joined(separator: "\n"))\n\(fence.close)"
            if wantsHTML {
                let language = fence.language.isEmpty ? "" : " class=\"language-\(Self.escape(fence.language))\""
                html += "<pre><code\(language)>\(Self.escape(lines.joined(separator: "\n")))</code></pre>"
            }
        } else {
            // A patch's own lines draw no text and are not in it.
            let text = (begin...end).compactMap { index -> String? in
                let text = document.displayText(index)
                return text.isEmpty && blocks[index].kind == .diffLine && !blocks[index].isLine ? nil : text
            }.joined(separator: "\n")
            markdown += text
            if wantsHTML { html += "<pre>\(Self.escape(text))</pre>" }
        }
        return end + 1
    }

    /// Blocks drawn as one card that copies whole: a code fence, a tool call's output, a diff.
    static func family(_ kind: BlockKind) -> Int? {
        switch kind {
        case .codeLine: 0
        case .toolHeader, .toolLine, .toolMore: 1
        case .diffLine: 2
        default: nil
        }
    }

    private func markdownPrefix(_ block: Block, laid: LaidBlock?) -> String {
        switch block.kind {
        case .heading: return String(repeating: "#", count: max(1, min(6, Int(block.meta)))) + " "
        case .listItem:
            let indent = String(repeating: "  ", count: max(0, Int(block.meta)))
            if block.flags.contains(.ordered) {
                let line = source(block).drop { $0 == " " }
                let number = line.prefix { $0.isNumber }
                return indent + (number.isEmpty ? "1" : String(number)) + ". "
            }
            return indent + "- "
        case .quote: return "> "
        default: return ""
        }
    }

    /// The opening and closing fence lines and the language tag of the fence that opens at `offset`.
    static func fence(_ item: TranscriptItem, at offset: Int) -> (open: String, close: String, language: String) {
        // `richClipboard.htmlMarkdown`: the tag alone, which the page's own block carries.
        if item.leaves != nil { return ("```" + item.fenceTag(at: offset), "```", item.fenceTag(at: offset)) }
        let bytes = item.text
        let start = min(max(0, offset), bytes.count)
        var end = start
        while end < bytes.count, bytes[end] != 0x0A { end += 1 }
        let line = String(decoding: bytes[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = String(line.prefix { $0 == "`" || $0 == "~" })
        let language = line.dropFirst(marker.count).trimmingCharacters(in: .whitespaces)
            .prefix { !$0.isWhitespace && $0 != "{" }
        return (line.isEmpty ? "```" : line, marker.isEmpty ? "```" : marker, String(language))
    }

    struct Span {
        var markdown: String
        var html: String
    }

    /// The display text `from..<to` of a laid block as styled spans (runs merged by style): bold, italic, inline
    /// code and links from the runs CoreText laid out.
    static func spans(of laid: LaidBlock, from: Int, to: Int, boldIsPlain: Bool = false) -> [Span] {
        let text = laid.text as NSString
        guard to > from else { return [] }
        struct Style: Equatable { var bold = false, italic = false, code = false, link: String? }
        var styles: [(NSRange, Style)] = []
        for line in laid.lines {
            for run in (CTLineGetGlyphRuns(line.line) as? [CTRun]) ?? [] {
                let range = CTRunGetStringRange(run)
                let piece = NSIntersectionRange(NSRange(location: range.location, length: range.length),
                                                NSRange(location: from, length: to - from))
                guard piece.length > 0 else { continue }
                let attributes = CTRunGetAttributes(run) as NSDictionary
                var style = Style()
                if let font = runFont(attributes) {
                    let traits = CTFontGetSymbolicTraits(font)
                    style.bold = traits.contains(.traitBold) && !boldIsPlain
                    style.italic = traits.contains(.traitItalic)
                }
                style.code = attributes[TranscriptAttribute.inlineCode.rawValue] != nil
                if style.code { style.bold = false; style.italic = false }
                style.link = laid.linkRanges.first { NSIntersectionRange($0.0, piece).length > 0 }
                    .flatMap { $0.1 < laid.links.count ? laid.links[$0.1] : nil }
                styles.append((piece, style))
            }
        }
        styles.sort { $0.0.location < $1.0.location }
        // Text no run covers (a line's trailing newline) stays plain.
        var merged: [(String, Style)] = []
        var cursor = from
        func add(_ string: String, _ style: Style) {
            if let lastStyle = merged.last?.1, lastStyle == style { merged[merged.count - 1].0 += string } else { merged.append((string, style)) }
        }
        for (range, style) in styles where range.location >= cursor {
            if range.location > cursor { add(text.substring(with: NSRange(location: cursor, length: range.location - cursor)), Style()) }
            add(text.substring(with: range), style)
            cursor = NSMaxRange(range)
        }
        if cursor < to { add(text.substring(with: NSRange(location: cursor, length: to - cursor)), Style()) }
        return merged.compactMap { string, style in
            let string = InlineRoom.words(string)
            guard !string.isEmpty else { return nil }
            var markdown = style.code ? "`\(string)`" : string
            var html = escape(string)
            if style.code { html = "<code>\(html)</code>" }
            if style.bold, style.italic { markdown = "***\(markdown)***"; html = "<strong><em>\(html)</em></strong>" }
            else if style.bold { markdown = "**\(markdown)**"; html = "<strong>\(html)</strong>" }
            else if style.italic { markdown = "*\(markdown)*"; html = "<em>\(html)</em>" }
            if let link = style.link, InlineMarkdown.isAllowedLink(link) {
                markdown = "[\(markdown)](\(link))"
                html = "<a href=\"\(escape(link))\">\(html)</a>"
            }
            return Span(markdown: markdown, html: html)
        }
    }

    /// A table's display text (cells split by tabs, rows by newlines) as an HTML table.
    static func tableHTML(_ text: String) -> String {
        let rows = text.split(separator: "\n", omittingEmptySubsequences: false).map { row in
            "<tr>" + row.split(separator: "\t", omittingEmptySubsequences: false).map { "<td>\(escape(String($0)))</td>" }
                .joined() + "</tr>"
        }
        return "<table>\(rows.joined())</table>"
    }

    static func escape(_ string: String) -> String {
        string.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}
