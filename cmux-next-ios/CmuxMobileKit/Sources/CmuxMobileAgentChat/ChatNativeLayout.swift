#if os(iOS)
import CmuxMobileDesign
import CmuxMobileMarkdown
import CmuxMobileModel
import UIKit

/// What a native transcript row is laid out for: its width, the text size and the
/// person's code-wrap setting. A layout is kept until one of these changes.
struct ChatNativeEnvironment: Hashable, Sendable {
    var width: CGFloat
    var category: UIContentSizeCategory
    var wrapCode: Bool
}

/// One transcript row laid out for UIKit: the look of the SwiftUI rows it replaces
/// (`MarkdownBlockView`, `CodeCard`, `MarkdownTableView`, the session line), as frames and
/// attributed text measured once at one width. Pure value work, so the transcript lays rows
/// out off the main thread and a row that scrolls in only places views.
struct ChatNativeLayout: @unchecked Sendable {
    struct Text {
        var text: NSAttributedString
        var frame: CGRect
        /// A markdown heading: VoiceOver reads it as a heading (rotor navigation).
        var isHeader = false
    }

    struct Symbol {
        var name: String
        var font: UIFont
        var color: UIColor
        var frame: CGRect
    }

    /// A filled rounded rectangle under the row's text (a bubble, a card).
    struct Box {
        var frame: CGRect
        var fill: UIColor
        var radius: CGFloat
        /// A 0.5 pt border in the separator color at half opacity.
        var bordered = false
    }

    /// Text that scrolls sideways in its own area (diff lines), with a trailing fade.
    struct Scroller {
        var frame: CGRect
        var text: Text
        var contentWidth: CGFloat
    }

    /// What a tap in a region of the row does.
    enum Hit: Sendable, Equatable {
        /// Opens or closes a disclosure (a tool row, a group, a thought, a long diff).
        case toggle(String)
        case openDiff(fileID: String?)
        /// Copies the answer; the symbol at the index turns into a checkmark for a moment.
        case copyAnswer(symbol: Int)
        case shareAnswer
        case retry
    }

    /// A tap region and how assistive technologies present it (a button with this label).
    struct HitArea {
        var frame: CGRect
        var hit: Hit
        var label: String
        /// The edited-files card's file index (its label adds "viewed" when the file is).
        var file: Int?
        /// The region is a disclosure ("collapsed" until opened).
        var isDisclosure = false
    }

    /// Text runs, SF symbols, boxes, separators and tap regions, positioned in the row.
    struct Drawn {
        var boxes: [Box] = []
        var texts: [Text] = []
        var symbols: [Symbol] = []
        var bars: [CGRect] = []
        /// A full-width hairline (a markdown rule).
        var rule: CGRect?
        /// Hairlines in the separator color (a card's dividers).
        var separators: [CGRect] = []
        var scrollers: [Scroller] = []
        var hits: [HitArea] = []
        /// A button that opens the row's "More" menu.
        var menuButton: CGRect?
        /// The whole row is one accessibility element with this label.
        var accessibilityLabel: String?
        /// File rows' symbols (by index into `symbols`) that show the viewed mark when the
        /// file at the index is viewed.
        var viewedMarks: [(symbol: Int, file: Int)] = []
    }

    struct Code {
        var code: String
        var language: String?
        var symbol: String
        var title: NSAttributedString
        var body: NSAttributedString
        /// The code's own size (wider than the card when lines do not wrap).
        var bodySize: CGSize
        var lineCount: Int
        /// The card is cut to its cap with "Show all N lines".
        var capped: Bool
        var cardHeight: CGFloat
        var showAll: NSAttributedString
        /// The code drawn as labels of `pieceLines` lines each, frames in the body's space: a long
        /// card draws in layers of a screen or so, not one of 9,000 pt (past the largest texture at
        /// 3x), and a capped card has only the pieces inside its cap, so it costs a short card's
        /// drawing however long its code.
        var pieces: [Piece] = []

        struct Piece {
            var text: NSAttributedString
            var frame: CGRect
        }
    }

    /// Lines in each of a code card's labels.
    static let pieceLines = 60

    struct Table {
        var cells: [Text]
        var rules: [CGRect]
        var contentSize: CGSize
        var plainText: String
    }

    enum Content {
        case drawn(Drawn)
        case code(Code)
        case table(Table)
    }

    var content: Content
    var height: CGFloat

    // MARK: Building

    /// nil: the row stays SwiftUI (math needs the web renderer).
    static func make(_ kind: ChatRow.Kind, id: String, expanded: Bool, environment: ChatNativeEnvironment) -> ChatNativeLayout? {
        // At accessibility sizes the SwiftUI rows stack and wrap (`ChatNativeEligibility`).
        guard !environment.category.isAccessibilityCategory else { return nil }
        let styles = NativeTextStyles(category: environment.category)
        let width = environment.width
        switch kind {
        case .sessionStart(let date, let earlier):
            let font = styles.font(.footnote)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            let text = NSAttributedString(string: ChatRow.sessionLine(date, earlier: earlier),
                                          attributes: [.font: font, .foregroundColor: UIColor.tertiaryLabel, .paragraphStyle: paragraph])
            let size = measure(text, width: width)
            return ChatNativeLayout(content: .drawn(Drawn(texts: [Text(text: text, frame: CGRect(x: 0, y: 8, width: width, height: size.height))])),
                                    height: 8 + size.height + 20)
        case .block(_, let block):
            return make(block.kind, expanded: expanded, width: width, styles: styles, wrapCode: environment.wrapCode)
        default:
            return ChatNativeWidgets(width: width, styles: styles).make(kind, id: id, expanded: expanded)
        }
    }

    static func make(_ kind: MarkdownBlock.Kind, expanded: Bool, width: CGFloat, styles: NativeTextStyles, wrapCode: Bool) -> ChatNativeLayout? {
        let body = styles.font(.body)
        switch kind {
        case .paragraph(let source):
            if ChatInlineText.needsWeb(source) { return nil }
            let text = ChatInlineText.make(source, font: body, color: .label)
            let size = measureRun(text, width: width)
            return ChatNativeLayout(content: .drawn(Drawn(texts: [Text(text: text, frame: CGRect(x: 0, y: 0, width: width, height: size.height))])),
                                    height: size.height)
        case .heading(let level, let source):
            let font: UIFont = level == 1 ? styles.font(.title3, weight: .bold) : level == 2 ? styles.font(.headline) : styles.font(.subheadline, weight: .bold)
            let text = ChatInlineText.make(source, font: font, color: .label)
            let top: CGFloat = level <= 2 ? 6 : 2
            let size = measure(text, width: width)
            return ChatNativeLayout(content: .drawn(Drawn(texts: [Text(text: text, frame: CGRect(x: 0, y: top, width: width, height: size.height),
                                                                       isHeader: true)])),
                                    height: top + size.height)
        case .quote(let source):
            let text = ChatInlineText.make(source, font: body, color: .secondaryLabel)
            let size = measureRun(text, width: width - 15)
            return ChatNativeLayout(content: .drawn(Drawn(texts: [Text(text: text, frame: CGRect(x: 15, y: 0, width: width - 15, height: size.height))],
                                                          bars: [CGRect(x: 0, y: 0, width: 3, height: size.height)])),
                                    height: size.height)
        case .rule:
            let line = 1 / 3.0
            return ChatNativeLayout(content: .drawn(Drawn(rule: CGRect(x: 0, y: 4, width: width, height: line))), height: 8 + line)
        case .list(let list):
            return listLayout(list, width: width, styles: styles)
        case .code(let language, let code, _):
            return codeLayout(language: language, code: code, expanded: expanded, width: width, styles: styles, wrapCode: wrapCode)
        case .table(let table):
            return tableLayout(table, width: width, styles: styles)
        case .math:
            return nil
        }
    }

    /// `MarkdownListView`: rows 8 pt apart, a marker column at least 14 pt wide (trailing
    /// aligned, on the first baseline), 8 pt to the text, 20 pt per depth plus 4.
    private static func listLayout(_ list: MarkdownList, width: CGFloat, styles: NativeTextStyles) -> ChatNativeLayout? {
        let body = styles.font(.body)
        var drawn = Drawn()
        var y: CGFloat = 0
        for (index, item) in list.items.enumerated() {
            if ChatInlineText.needsWeb(item.text) { return nil }
            let lead = CGFloat(item.depth) * 20 + 4
            var markerWidth: CGFloat = 14
            if let checked = item.checked {
                let font = styles.font(.subheadline)
                let name = checked ? "checkmark.square.fill" : "square"
                let size = ChatSymbols.image(name, font)?.size ?? CGSize(width: 16, height: 16)
                markerWidth = max(14, size.width)
                // On the text's first line, centered on its x-height band like a baseline-aligned glyph.
                let lineMid = body.ascender - body.xHeight / 2
                drawn.symbols.append(Symbol(name: name, font: font, color: checked ? .cmuxMobileSuccess : .secondaryLabel,
                                            frame: CGRect(x: lead + markerWidth - size.width, y: y + lineMid - size.height / 2,
                                                          width: size.width, height: size.height)))
            } else {
                let markerFont = item.ordinal != nil ? UIFont.monospacedDigitSystemFont(ofSize: body.pointSize, weight: .regular) : body
                let mark = item.ordinal.map { "\($0)." } ?? (item.depth == 0 ? "•" : "◦")
                let marker = ChatLayoutCache.text(mark, font: markerFont, color: .secondaryLabel, paragraph: nil, plain: true) {
                    NSAttributedString(string: mark, attributes: [.font: markerFont, .foregroundColor: UIColor.secondaryLabel])
                }
                // As drawn (no leading), so its line sits where the item's first line does.
                let size = measureDrawn(marker, width: .greatestFiniteMagnitude)
                markerWidth = max(14, size.width)
                drawn.texts.append(Text(text: marker, frame: CGRect(x: lead + markerWidth - size.width, y: y, width: size.width, height: size.height)))
            }
            let x = lead + markerWidth + 8
            let text = ChatInlineText.make(item.text, font: body, color: .label)
            // The label hugs the text it draws: `measure` adds the font's leading to every line,
            // which UILabel does not draw, and UILabel centers its text in a taller frame. That
            // pushed an item's first line down by half a leading per line, below its marker. Items
            // are 8 pt apart, as `MarkdownListView`, whatever their length.
            let drawnHeight = measureDrawn(text, width: max(width - x, 20)).height
            drawn.texts.append(Text(text: text, frame: CGRect(x: x, y: y, width: max(width - x, 20), height: drawnHeight)))
            y += drawnHeight
            if index < list.items.count - 1 { y += 8 }
        }
        return ChatNativeLayout(content: .drawn(drawn), height: y)
    }

    /// `CodeCard`: a 40 pt header (glyph, language, copy), mono code 4 pt under it with 16 pt
    /// sides and bottom, capped at 480 pt with "Show all N lines".
    private static func codeLayout(language: String?, code: String, expanded: Bool, width: CGFloat, styles: NativeTextStyles,
                                   wrapCode: Bool) -> ChatNativeLayout {
        let codeSize = styles.scaled(13, relativeTo: .footnote)
        let font = UIFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
        let lang = language?.lowercased() ?? ""
        let lineCount = code.reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
        let maxHeight: CGFloat = 480
        let capped = !expanded && CGFloat(lineCount) * codeSize * 1.46 + 20 > maxHeight
        // Capped, only the lines its first piece can show are coloured and laid out: a streaming
        // 1,200-line block was highlighted whole with each token (the chat bench's giantstream).
        let shownCode = capped ? Self.prefix(code, lines: pieceLines) : code
        let body = codeText(shownCode, language: lang, font: font, lineSpacing: codeSize * 0.46)
        let codeWidth = wrapCode ? max(width - 32, 20) : CGFloat.greatestFiniteMagnitude
        // Capped, the pieces past the cap are never laid out or drawn.
        let (pieces, bodySize) = codePieces(body, lineCount: capped ? min(lineCount, pieceLines) : lineCount, width: codeWidth, gap: codeSize * 0.46,
                                            through: capped ? maxHeight : .greatestFiniteMagnitude)
        let scrollHeight = capped ? maxHeight - 40 : 4 + bodySize.height + 16
        let isShell = ["bash", "sh", "shell", "zsh", "console"].contains(lang)
        let symbol = lang == "diff" ? "plus.forwardslash.minus" : (isShell ? "terminal" : "chevron.left.forwardslash.chevron.right")
        let title = NSAttributedString(string: displayLanguage(language),
                                       attributes: [.font: styles.font(.footnote, weight: .medium), .foregroundColor: UIColor.secondaryLabel])
        let showAll = NSAttributedString(string: "Show all \(lineCount) lines",
                                         attributes: [.font: styles.font(.subheadline, weight: .semibold), .foregroundColor: UIColor.label])
        let card = Code(code: code, language: language, symbol: symbol, title: title, body: body, bodySize: bodySize, lineCount: lineCount,
                        capped: capped, cardHeight: 40 + scrollHeight, showAll: showAll, pieces: pieces)
        return ChatNativeLayout(content: .code(card), height: card.cardHeight)
    }

    /// The first `lines` lines of `text`.
    static func prefix(_ text: String, lines: Int) -> String {
        var count = 0
        var index = text.utf8.startIndex
        while index != text.utf8.endIndex {
            if text.utf8[index] == 0x0A {
                count += 1
                if count == lines { return String(text[..<index]) }
            }
            index = text.utf8.index(after: index)
        }
        return text
    }

    /// `body` cut into pieces of `pieceLines` lines, each measured at `width` and placed under the last
    /// with the code's line spacing between them, up to the first piece that starts past `limit`.
    /// The size is the pieces' (all of them when none is left out).
    static func codePieces(_ body: NSAttributedString, lineCount: Int, width: CGFloat, gap: CGFloat,
                           through limit: CGFloat) -> ([Code.Piece], CGSize) {
        guard lineCount > pieceLines else {
            let size = measure(body, width: width)
            return ([Code.Piece(text: body, frame: CGRect(origin: .zero, size: size))], size)
        }
        let string = body.string as NSString
        var pieces: [Code.Piece] = []
        var start = 0
        var y: CGFloat = 0
        var widest: CGFloat = 0
        while start < string.length, y < limit {
            var end = start
            var lines = 0
            while end < string.length, lines < pieceLines {
                let line = string.lineRange(for: NSRange(location: end, length: 0))
                end = NSMaxRange(line)
                lines += 1
            }
            // The piece's last line break is the gap to the next piece, not a blank line in it.
            var length = end - start
            if length > 0, end <= string.length, string.character(at: end - 1) == 0x0A { length -= 1 }
            let text = body.attributedSubstring(from: NSRange(location: start, length: length))
            let size = measure(text, width: width)
            pieces.append(Code.Piece(text: text, frame: CGRect(x: 0, y: y, width: size.width, height: size.height)))
            widest = max(widest, size.width)
            y += size.height
            start = end
            if start < string.length { y += gap }
        }
        return (pieces, CGSize(width: widest, height: y))
    }

    private static func displayLanguage(_ language: String?) -> String {
        guard let language, !language.isEmpty else { return "Code" }
        let names = ["swift": "Swift", "py": "Python", "python": "Python", "ts": "TypeScript", "typescript": "TypeScript",
                     "js": "JavaScript", "javascript": "JavaScript", "rs": "Rust", "rust": "Rust", "sh": "Bash", "bash": "Bash",
                     "zsh": "Zsh", "diff": "Diff", "json": "JSON", "yaml": "YAML", "toml": "TOML", "go": "Go", "tsx": "TSX", "md": "Markdown"]
        return names[language.lowercased()] ?? language.capitalized
    }

    /// `CodeHighlightCache`'s colors: diff lines by their marker, else the syntax palette.
    static func codeText(_ code: String, language: String, font: UIFont, lineSpacing: CGFloat) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = .byCharWrapping
        // Code reads left to right in every language: `.natural` followed the phone's direction, so
        // on an Arabic phone each line was right-aligned and a shorter line sat further right.
        paragraph.alignment = .left
        paragraph.baseWritingDirection = .leftToRight
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor.label, .paragraphStyle: paragraph]
        let output = NSMutableAttributedString()
        if language == "diff" {
            let lines = code.split(separator: "\n", omittingEmptySubsequences: false)
            for (index, line) in lines.enumerated() {
                var attributes = base
                if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("diff ") || line.hasPrefix("index ") {
                    attributes[.foregroundColor] = UIColor.tertiaryLabel
                } else if line.hasPrefix("@@") {
                    attributes[.foregroundColor] = UIColor.cmuxMobileSyntaxFunction
                } else if line.hasPrefix("+") {
                    attributes[.foregroundColor] = UIColor.cmuxMobileDiffAddText
                } else if line.hasPrefix("-") {
                    attributes[.foregroundColor] = UIColor.cmuxMobileDiffDelText
                }
                output.append(NSAttributedString(string: String(line) + (index < lines.count - 1 ? "\n" : ""), attributes: attributes))
            }
            return output
        }
        for piece in SyntaxHighlighter(language: language.isEmpty ? nil : language).pieces(code) {
            var attributes = base
            if let token = piece.token { attributes[.foregroundColor] = SyntaxHighlighter.uiColor(token) }
            output.append(NSAttributedString(string: piece.text, attributes: attributes))
        }
        return output
    }

    /// `MarkdownTableView`: cells 72...236 pt of text with 12/10 pt padding, a hairline between
    /// rows, 8 pt of room at each end, in a scroll area that bleeds to the screen edges.
    private static func tableLayout(_ table: MarkdownTable, width: CGFloat, styles: NativeTextStyles) -> ChatNativeLayout? {
        let font = styles.font(.subheadline)
        let bold = styles.font(.subheadline, weight: .semibold)
        let columns = table.columnCount
        let rows = [table.header] + table.rows
        var texts: [[NSAttributedString]] = []
        var sizes: [[CGSize]] = []
        var labelHeights: [Int: [Int: CGFloat]] = [:]
        var widths = Array(repeating: CGFloat(72), count: columns)
        for (r, row) in rows.enumerated() {
            var line: [NSAttributedString] = []
            var lineSizes: [CGSize] = []
            for c in 0..<columns {
                let source = c < row.count ? row[c] : ""
                if ChatInlineText.needsWeb(source) { return nil }
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = 5
                switch c < table.alignments.count ? table.alignments[c] : .leading {
                case .leading: paragraph.alignment = .left
                case .center: paragraph.alignment = .center
                case .trailing: paragraph.alignment = .right
                }
                let text = ChatInlineText.make(source, font: r == 0 ? bold : font, color: .label, paragraph: paragraph)
                let ideal = measure(text, width: .greatestFiniteMagnitude).width
                let cellWidth = min(max(ideal, 72), 236)
                let size = measure(text, width: cellWidth)
                widths[c] = max(widths[c], cellWidth)
                line.append(text)
                // The row's height as SwiftUI sets it: lines of the cell font's height (a monospaced
                // run such as `0` does not make its line taller), 5 pt between lines.
                let lines = lineCount(text, width: cellWidth)
                let base = ((r == 0 ? bold : font).lineHeight * 3).rounded(.up) / 3
                lineSizes.append(CGSize(width: cellWidth, height: CGFloat(lines) * base + CGFloat(lines - 1) * 5))
                labelHeights[r, default: [:]][c] = size.height
            }
            texts.append(line)
            sizes.append(lineSizes)
        }
        var cells: [Text] = []
        var rules: [CGRect] = []
        var y: CGFloat = 0
        let lead: CGFloat = 8
        let total = widths.reduce(0) { $0 + $1 + 24 }
        let hairline = 1 / 3.0
        for (r, line) in texts.enumerated() {
            if r > 0 {
                rules.append(CGRect(x: lead, y: y, width: total, height: hairline))
                y += hairline
            }
            let rowHeight = (sizes[r].map(\.height).max() ?? 0) + 20
            var x = lead
            for (c, text) in line.enumerated() {
                // Each cell's text is as wide as its column, so the column's alignment applies across it.
                cells.append(Text(text: text, frame: CGRect(x: x + 12, y: y + 10, width: widths[c],
                                                            height: max(sizes[r][c].height, labelHeights[r]?[c] ?? 0))))
                x += widths[c] + 24
            }
            y += rowHeight
        }
        return ChatNativeLayout(content: .table(Table(cells: cells, rules: rules, contentSize: CGSize(width: total + lead * 2, height: y),
                                                      plainText: table.plainText)),
                                height: y)
    }

    /// The lines `text` takes at `width` (TextKit).
    static func lineCount(_ text: NSAttributedString, width: CGFloat) -> Int {
        guard text.length > 0 else { return 1 }
        if let sizes = ChatLayoutCache.sizes(of: text) { return sizes.lineCount(width: width) { countLines(text, width: width) } }
        return countLines(text, width: width)
    }

    private static func countLines(_ text: NSAttributedString, width: CGFloat) -> Int {
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        var lines = 0
        manager.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: manager.numberOfGlyphs)) { _, _, _, _, _ in lines += 1 }
        return max(lines, 1)
    }

    /// How every native row's label breaks lines: none of UILabel's default `.standard` strategy
    /// (push-out of a last short line, hyphenation, Hangul word priority), which `measure` and
    /// `lineCount` (TextKit, `boundingRect`) do not apply. With it, a long pasted log wrapped into
    /// more lines than its row was laid out for and drew over the rows below.
    static let labelLineBreakStrategy: NSParagraphStyle.LineBreakStrategy = []

    /// Text laid out at `width` as UILabel draws it, rounded up to the pixel grid.
    static func measure(_ text: NSAttributedString, width: CGFloat) -> CGSize {
        guard text.length > 0 else { return .zero }
        if let sizes = ChatLayoutCache.sizes(of: text) { return sizes.size(width: width, leading: true) { bounds(text, width: width, leading: true) } }
        return bounds(text, width: width, leading: true)
    }

    /// `text` laid out at `width`, with the font's leading between lines or without it.
    private static func bounds(_ text: NSAttributedString, width: CGFloat, leading: Bool) -> CGSize {
        let rect = text.boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                     options: leading ? [.usesLineFragmentOrigin, .usesFontLeading] : [.usesLineFragmentOrigin], context: nil)
        return CGSize(width: (rect.width * 3).rounded(.up) / 3, height: (rect.height * 3).rounded(.up) / 3)
    }

    /// The most a text run's frame is taller than the text its label draws, in points.
    static let slackLimit: CGFloat = 34
    /// A run shorter than this is not measured a second time (its slack is far under the limit).
    private static let slackCheckedFrom: CGFloat = 272

    /// The size of a paragraph's or a quote's frame at `width`: `measure`'s, until that is more
    /// than `slackLimit` taller than the text the label draws; from there the drawn text's height
    /// plus `slackLimit`.
    ///
    /// `measure` counts the font's leading under every line and UILabel draws none, centering its
    /// text in the frame, so the frame's extra height (at body size about 1.7 pt a line) showed
    /// as blank chat above and below the text. A dozen lines hid it in the space between blocks;
    /// an answer that was one paragraph of 4,000 words (some 570 lines) had about 500 pt of
    /// blank at each end, a screen of nothing where its last lines should be (fleet pair,
    /// 2026-12-11). Under the limit nothing changes, and a paragraph that grows past it while
    /// it streams keeps growing a line at a time.
    static func measureRun(_ text: NSAttributedString, width: CGFloat) -> CGSize {
        let size = measure(text, width: width)
        guard size.height >= slackCheckedFrom else { return size }
        let drawn = measureDrawn(text, width: width).height
        guard size.height - drawn > slackLimit else { return size }
        return CGSize(width: size.width, height: drawn + slackLimit)
    }

    /// Text at `width` exactly as a multi-line UILabel draws it: lines at their glyphs' own heights
    /// plus the paragraph's line spacing between them, with no font leading (UILabel draws none; a
    /// fleet probe at body 17 pt matched UILabel's `textRect` to the pixel from 1 to 2,500 lines),
    /// rounded up to the pixel grid. For a label whose frame must hug its text.
    static func measureDrawn(_ text: NSAttributedString, width: CGFloat) -> CGSize {
        guard text.length > 0 else { return .zero }
        if let sizes = ChatLayoutCache.sizes(of: text) { return sizes.size(width: width, leading: false) { bounds(text, width: width, leading: false) } }
        return bounds(text, width: width, leading: false)
    }
}

/// Inline markdown to UIKit text with `InlineMarkdownCache`'s look: bold, italic, code in the
/// monospaced variant of the font on the fill color, strikethrough, links underlined in the text
/// color, and file paths in code linked (the chat opens their preview). 5 pt between lines.
enum ChatInlineText {
    static func make(_ source: String, font: UIFont, color: UIColor, paragraph: NSParagraphStyle? = nil) -> NSAttributedString {
        // Parsed once for the same source and look (`ChatLayoutCache`): a list or a table that
        // streams in asks for every item and cell again with each stretch of text.
        ChatLayoutCache.text(source, font: font, color: color, paragraph: paragraph, plain: false) {
            build(source, font: font, color: color, paragraph: paragraph)
        }
    }

    private static func build(_ source: String, font: UIFont, color: UIColor, paragraph: NSParagraphStyle?) -> NSAttributedString {
        let style: NSParagraphStyle = paragraph ?? {
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 5
            return style
        }()
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .inlineOnlyPreservingWhitespace, failurePolicy: .returnPartiallyParsedIfPossible
        )
        let parsed = (try? AttributedString(markdown: source, options: options)) ?? AttributedString(source)
        let output = NSMutableAttributedString()
        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: color, .paragraphStyle: style]
            var traits: UIFontDescriptor.SymbolicTraits = []
            var mono = false
            var link = run.link
            if let intent = run.inlinePresentationIntent {
                if intent.contains(.stronglyEmphasized) { traits.insert(.traitBold) }
                if intent.contains(.emphasized) { traits.insert(.traitItalic) }
                if intent.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
                if intent.contains(.code) {
                    mono = true
                    attributes[.backgroundColor] = UIColor.cmuxMobileFill
                    if link == nil, let path = MarkdownFilePath(text)?.url {
                        link = path
                    } else if link == nil, let url = URL(string: text), CmuxLink(url: url) != nil {
                        link = url
                    }
                }
            }
            var runFont = font
            if mono {
                let weight = (font.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat
                runFont = UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: UIFont.Weight(weight ?? 0))
            }
            if !traits.isEmpty, let descriptor = runFont.fontDescriptor.withSymbolicTraits(runFont.fontDescriptor.symbolicTraits.union(traits)) {
                runFont = UIFont(descriptor: descriptor, size: runFont.pointSize)
            }
            attributes[.font] = runFont
            if let link {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                attributes[.foregroundColor] = UIColor.label
                attributes[NativeMarkdownLayout.linkKey] = link
            }
            output.append(NSAttributedString(string: text, attributes: attributes))
        }
        return output
    }

    /// Inline math goes to the web renderer (the SwiftUI row draws it).
    static func needsWeb(_ text: String) -> Bool {
        // Math has a `$` or a backslash in it: text without either needs no parse to say so.
        guard MarkdownScan.mayHoldMath(text) else { return false }
        return MarkdownDocument(parsing: text).needsWebRenderer
    }
}
#endif

#if os(iOS)
/// The transcript's native row layouts, by row id: kept while the row's revision, its
/// expanded state and the environment stay the same. Rows are laid out in batches on a
/// background task (prefetch, or rows whose height is still an estimate); a row needed on
/// screen before its batch lands is laid out on the spot.
@MainActor
final class ChatNativeLayouts {
    struct Job: Sendable {
        var id: String
        var revision: Int
        var kind: ChatRow.Kind
        var expanded: Bool
    }

    private struct Entry {
        var revision: Int
        var expanded: Bool
        /// nil: the row stays SwiftUI (math).
        var layout: ChatNativeLayout?
    }

    var environment: ChatNativeEnvironment? {
        didSet {
            guard environment != oldValue else { return }
            entries = [:]
            queued = [:]
            alternates = [:]
            generation &+= 1
        }
    }
    private var entries: [String: Entry] = [:]
    /// The other state of rows a tap flips (a code card cut to its cap, and the same card shown whole):
    /// laid out off the main thread while the row is on screen (`prepareAlternate`), so the tap's frame
    /// takes it from here instead of laying out a 400-line card (syntax colours and text) on the spot.
    /// The state a tap leaves stays here too, so flipping it back is free as well.
    private var alternates: [String: Entry] = [:]
    private var alternatesQueued: [String: Queued] = [:]
    /// At most this many rows keep an alternate (a screen holds a few code cards).
    static let alternateCap = 12
    /// Rows with a layout on its way, and for which revision, state and environment: a
    /// newer revision or a new environment queues the row again instead of waiting for a
    /// batch whose result will be discarded.
    private struct Queued: Equatable {
        var generation: Int
        var revision: Int
        var expanded: Bool
    }
    private var queued: [String: Queued] = [:]
    private var generation = 0
    /// Rows laid out on the main thread / off it (tests and the rig's log).
    private(set) var madeNow = 0
    private(set) var madeOffMain = 0

    func reset() {
        entries = [:]
        queued = [:]
        alternates = [:]
        alternatesQueued = [:]
        generation &+= 1
    }

    func retain(_ ids: Set<String>) {
        entries = entries.filter { ids.contains($0.key) }
        alternates = alternates.filter { ids.contains($0.key) }
    }

    /// The row's entry in this state: its kept one, or its alternate (which then becomes the kept one).
    private func entry(_ id: String, revision: Int, expanded: Bool) -> Entry? {
        if let entry = entries[id], entry.revision == revision, entry.expanded == expanded { return entry }
        guard let alternate = alternates[id], alternate.revision == revision, alternate.expanded == expanded else { return nil }
        alternates[id] = entries[id].flatMap { $0.revision == revision ? $0 : nil }
        entries[id] = alternate
        alternatesTaken += 1
        return alternate
    }

    func has(_ id: String, revision: Int, expanded: Bool) -> Bool {
        entry(id, revision: revision, expanded: expanded) != nil
    }

    /// The row's height if it is laid out natively (nil when unknown or SwiftUI).
    func height(_ id: String, revision: Int, expanded: Bool) -> CGFloat? {
        entry(id, revision: revision, expanded: expanded)?.layout?.height
    }

    /// Alternates a tap took (tests and the rig's log).
    private(set) var alternatesTaken = 0

    /// Whether the row's other state is laid out and waiting (tests).
    func hasAlternate(_ id: String) -> Bool { alternates[id] != nil }

    /// The row's layout, made here if missing (nil: SwiftUI, or no environment yet).
    @discardableResult
    func makeNow(_ row: ChatRow, revision: Int, expanded: Bool) -> ChatNativeLayout? {
        if let entry = entry(row.id, revision: revision, expanded: expanded) { return entry.layout }
        guard let environment else { return nil }
        madeNow += 1
        #if DEBUG
        let start = CACurrentMediaTime()
        defer { ChatRowCost.add(row.costKind, "sync", CACurrentMediaTime() - start) }
        #endif
        let layout = ChatNativeLayout.make(row.kind, id: row.id, expanded: expanded, environment: environment)
        entries[row.id] = Entry(revision: revision, expanded: expanded, layout: layout)
        return layout
    }

    /// The layouts of `jobs`, made before this returns: rows the list shows in this frame (a jump
    /// to the newest turn puts two screens of them in at once).
    ///
    /// One after another on the calling (main) thread, never on every core at once while the main
    /// thread waits (`DispatchQueue.concurrentPerform`, as this did): the first text layout of a
    /// launch initializes TextKit (`+[NSParagraphArbitrator initialize]` registers defaults and
    /// posts a notification that waits for the main thread), so on a worker it waited for the main
    /// thread while the main thread waited for it, and the app hung for good on opening a chat
    /// (spindump, 2026-12-07, a gallery chat's first frame). All cores at once had measured no faster.
    func makeTogether(_ jobs: [Job]) {
        guard let environment else { return }
        let fresh = jobs.filter { !has($0.id, revision: $0.revision, expanded: $0.expanded) }
        guard fresh.count > 1 else { return }
        #if DEBUG
        let start = CACurrentMediaTime()
        defer { ChatRowCost.add("together", "sync", CACurrentMediaTime() - start) }
        #endif
        for job in fresh {
            entries[job.id] = Entry(revision: job.revision, expanded: job.expanded,
                                    layout: ChatNativeLayout.make(job.kind, id: job.id, expanded: job.expanded, environment: environment))
        }
        madeNow += fresh.count
    }

    /// Lays out off the main thread the other state of `job`'s row (`alternates`): what a tap on it shows.
    func prepareAlternate(_ job: Job) {
        guard let environment else { return }
        let generation = generation
        let want = Queued(generation: generation, revision: job.revision, expanded: job.expanded)
        if let alternate = alternates[job.id], alternate.revision == job.revision, alternate.expanded == job.expanded { return }
        guard alternatesQueued[job.id] != want else { return }
        alternatesQueued[job.id] = want
        Task { [weak self] in
            let layout = await Task.detached(priority: .utility) {
                ChatNativeLayout.make(job.kind, id: job.id, expanded: job.expanded, environment: environment)
            }.value
            guard let self, self.generation == generation else { return }
            if self.alternatesQueued[job.id] == want { self.alternatesQueued[job.id] = nil }
            // Taken already (the tap came first and laid it out), or the row changed since.
            if let entry = self.entries[job.id], entry.revision != job.revision || entry.expanded == job.expanded { return }
            if self.alternates.count >= Self.alternateCap { self.alternates.removeAll() }
            self.alternates[job.id] = Entry(revision: job.revision, expanded: job.expanded, layout: layout)
        }
    }

    /// Lays out `jobs` off the main thread; `ready` gets the ids that landed (still current).
    func prepare(_ jobs: [Job], urgent: Bool, ready: @escaping @MainActor ([String]) -> Void) {
        guard let environment else { return }
        let generation = generation
        let fresh = jobs.filter { queued[$0.id] != Queued(generation: generation, revision: $0.revision, expanded: $0.expanded) }
        guard !fresh.isEmpty else { return }
        for job in fresh { queued[job.id] = Queued(generation: generation, revision: job.revision, expanded: job.expanded) }
        Task { [weak self] in
            let made = await Task.detached(priority: urgent ? .userInitiated : .utility) {
                fresh.map { ($0, ChatNativeLayout.make($0.kind, id: $0.id, expanded: $0.expanded, environment: environment)) }
            }.value
            guard let self else { return }
            for job in fresh where self.queued[job.id] == Queued(generation: generation, revision: job.revision, expanded: job.expanded) {
                self.queued[job.id] = nil
            }
            guard self.generation == generation else { return }
            var landed: [String] = []
            for (job, layout) in made where self.entries[job.id].map({ $0.revision < job.revision || $0.expanded != job.expanded }) ?? true {
                self.entries[job.id] = Entry(revision: job.revision, expanded: job.expanded, layout: layout)
                self.madeOffMain += 1
                landed.append(job.id)
            }
            if !landed.isEmpty { ready(landed) }
        }
    }
}
#endif

#if os(iOS)
/// SF Symbol images by name and font, made once (rows draw the same few symbols over and over).
enum ChatSymbols {
    // concurrency-allow: NSCache is documented thread-safe; layouts read it off the main thread.
    nonisolated(unsafe) private static let cache = NSCache<NSString, UIImage>()

    static func image(_ name: String, _ font: UIFont) -> UIImage? {
        let key = "\(name)|\(font.pointSize)|\(font.fontName)" as NSString
        if let hit = cache.object(forKey: key) { return hit }
        guard let image = UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(font: font)) else { return nil }
        cache.setObject(image, forKey: key)
        return image
    }
}
#endif
