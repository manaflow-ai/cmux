#if os(iOS)
import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import UIKit

/// The iPhone's look: the UIKit agent chat's (cmux-next-ios `ChatNativeLayout`, `ChatNativeWidgets`, `ChatTokens`),
/// compact like the ChatGPT app, at the person's Dynamic Type size (Large: body 17). Only the renderer is shared
/// with the Mac; the design is the phone's own (Aziz, 2026-12-19).
///
/// The phone's rows carry what the item model has no field for (the row's style, its icon, the gap above it) in
/// the item's id (`PhoneChatRowID`), so a row's look is a pure function of its item. Items without it (the
/// fixtures, the bench) take a style from their kind and role.
public final class PhoneChatPresenter: TranscriptPresenter {
    // Fonts, at the Dynamic Type size this was made at (UIKit's text styles).
    let body: CTFont, bodyBold: CTFont, bodyItalic: CTFont, bodyBoldItalic: CTFont, bodyMono: CTFont
    let subheadline: CTFont, subheadlineBold: CTFont, subheadlineSemibold: CTFont
    let footnote: CTFont, footnoteMedium: CTFont, footnoteSemibold: CTFont
    let title3Bold: CTFont, headlineSemibold: CTFont
    let mono: CTFont, monoMedium: CTFont, mono15: CTFont
    /// UIKit's line height (`UIFont.lineHeight`) of the body, subheadline, footnote and code fonts.
    let bodyLine: CGFloat, subheadlineLine: CGFloat, footnoteLine: CGFloat, monoLine: CGFloat
    let codeSize: CGFloat

    public let toolFoldLines = 12

    public init() {
        func font(_ style: UIFont.TextStyle, _ weight: UIFont.Weight? = nil) -> UIFont {
            let base = UIFont.preferredFont(forTextStyle: style)
            guard let weight else { return base }
            return UIFont.systemFont(ofSize: base.pointSize, weight: weight)
        }
        func traits(_ font: CTFont, _ traits: CTFontSymbolicTraits) -> CTFont {
            CTFontCreateCopyWithSymbolicTraits(font, 0, nil, traits, traits) ?? font
        }
        let bodyFont = font(.body)
        body = bodyFont as CTFont
        bodyBold = traits(body, .traitBold)
        bodyItalic = traits(body, .traitItalic)
        bodyBoldItalic = traits(body, [.traitBold, .traitItalic])
        bodyMono = UIFont.monospacedSystemFont(ofSize: bodyFont.pointSize, weight: .regular) as CTFont
        let sub = font(.subheadline)
        subheadline = sub as CTFont
        subheadlineBold = font(.subheadline, .bold) as CTFont
        subheadlineSemibold = font(.subheadline, .semibold) as CTFont
        let foot = font(.footnote)
        footnote = foot as CTFont
        footnoteMedium = font(.footnote, .medium) as CTFont
        footnoteSemibold = font(.footnote, .semibold) as CTFont
        title3Bold = font(.title3, .bold) as CTFont
        headlineSemibold = font(.headline, .semibold) as CTFont
        codeSize = UIFontMetrics(forTextStyle: .footnote).scaledValue(for: 13)
        let monoFont = UIFont.monospacedSystemFont(ofSize: codeSize, weight: .regular)
        mono = monoFont as CTFont
        monoMedium = UIFont.monospacedSystemFont(ofSize: codeSize, weight: .medium) as CTFont
        mono15 = UIFont.monospacedSystemFont(ofSize: sub.pointSize, weight: .regular) as CTFont
        bodyLine = bodyFont.lineHeight
        subheadlineLine = sub.lineHeight
        footnoteLine = foot.lineHeight
        monoLine = monoFont.lineHeight
    }

    // MARK: Colors

    /// The palette: the default roles' slots hold the phone's colors (the renderer's selection and the syntax
    /// highlighter's token roles index those), and the phone's own colors follow them.
    enum Color {
        static let label = ColorRole.text.rawValue
        static let secondary = ColorRole.secondary.rawValue
        static let fill = ColorRole.inlineCodeBackground.rawValue
        static let codeBackground = ColorRole.codeBackground.rawValue
        static let bubble = ColorRole.userCard.rawValue
        static let card = ColorRole.toolCard.rawValue
        static let border = ColorRole.cardBorder.rawValue
        static let added = ColorRole.diffAddedText.rawValue
        static let removed = ColorRole.diffRemovedText.rawValue
        static let danger = ColorRole.statusFailed.rawValue
        static let success = ColorRole.statusCompleted.rawValue
        static let separator = ColorRole.rule.rawValue
        static let tertiary = UInt8(ColorRole.allCases.count)
        static let function = tertiary + 1
        /// The tint (buttons such as "Show all N lines").
        static let accent = tertiary + 2
        /// A control held down (UIKit's highlighted cell and `.cmuxPressFill`).
        static let pressed = tertiary + 3
        /// A question's chosen option (`cmuxMobileFillSelected`).
        static let chosen = tertiary + 4
        static let background = ColorRole.background.rawValue
    }

    public func palette(dark: Bool) -> TranscriptPalette {
        let isDark = dark
        func pick(_ light: RGBA, _ darkValue: RGBA) -> RGBA { isDark ? darkValue : light }
        let label = pick(RGBA(hex: 0x000000), RGBA(hex: 0xFFFFFF))
        let secondary = pick(RGBA(hex: 0x3C3C43, alpha: 0.6), RGBA(hex: 0xEBEBF5, alpha: 0.6))
        let tertiary = pick(RGBA(hex: 0x3C3C43, alpha: 0.3), RGBA(hex: 0xEBEBF5, alpha: 0.3))
        let separator = pick(RGBA(hex: 0x3C3C43, alpha: 0.29), RGBA(hex: 0x545458, alpha: 0.6))
        let fill = pick(RGBA(hex: 0x000000, alpha: 0.05), RGBA(hex: 0xFFFFFF, alpha: 0.08))
        let background = pick(RGBA(hex: 0xFFFFFF), RGBA(hex: 0x000000))
        let table: [ColorRole: RGBA] = [
            .background: background, .text: label, .secondary: secondary, .link: label, .codeText: label,
            .inlineCodeBackground: fill,
            .codeBackground: pick(RGBA(hex: 0xF5F5F7), RGBA(hex: 0x1C1C1E)),
            .userCard: pick(RGBA(hex: 0xEDEDED), RGBA(hex: 0x2C2C2E)),
            .toolCard: pick(RGBA(hex: 0xF2F2F7), RGBA(hex: 0x1C1C1E)),
            .cardBorder: pick(RGBA(hex: 0x3C3C43, alpha: 0.145), RGBA(hex: 0x545458, alpha: 0.3)),
            .keyword: pick(RGBA(hex: 0xAD3DA4), RGBA(hex: 0xFF7AB2)),
            .string: pick(RGBA(hex: 0xD12F1B), RGBA(hex: 0xFC6A5D)),
            .comment: pick(RGBA(hex: 0x707F8C), RGBA(hex: 0x7F8C98)),
            .number: pick(RGBA(hex: 0x272AD8), RGBA(hex: 0xD9C97C)),
            .type: pick(RGBA(hex: 0x0B4F79), RGBA(hex: 0x5DD8FF)),
            .punctuation: label,
            .diffAddedBackground: RGBA(0, 0, 0, 0), .diffRemovedBackground: RGBA(0, 0, 0, 0),
            .diffAddedText: pick(RGBA(hex: 0x1A7F37), RGBA(hex: 0x3FB950)),
            .diffRemovedText: pick(RGBA(hex: 0xCF222E), RGBA(hex: 0xF85149)),
            .diffHunk: pick(RGBA(hex: 0x326D74), RGBA(hex: 0x67B7A4)),
            .statusRunning: secondary,
            .statusCompleted: pick(RGBA(hex: 0x34C759), RGBA(hex: 0x30D158)),
            .statusFailed: pick(RGBA(hex: 0xFF3B30), RGBA(hex: 0xFF453A)),
            .quoteBar: separator, .rule: separator, .imageFill: fill,
            // UIKit's text selection in the chat, measured: #CCDDED over white, #001D3A over black.
            .selection: pick(RGBA(hex: 0x0055A5, alpha: 0.2), RGBA(hex: 0x0074E8, alpha: 0.25)),
            .scrollIndicator: pick(RGBA(hex: 0x000000, alpha: 0.32), RGBA(hex: 0xFFFFFF, alpha: 0.36)),
        ]
        var palette = TranscriptPalette(table)
        palette.colors.append(tertiary)
        palette.colors.append(pick(RGBA(hex: 0x326D74), RGBA(hex: 0x67B7A4)))
        palette.colors.append(pick(RGBA(hex: 0x007AFF), RGBA(hex: 0x0A84FF)))
        palette.colors.append(pick(RGBA(hex: 0x000000, alpha: 0.08), RGBA(hex: 0xFFFFFF, alpha: 0.12)))
        palette.colors.append(pick(RGBA(hex: 0x000000, alpha: 0.1), RGBA(hex: 0xFFFFFF, alpha: 0.16)))
        palette.background = background
        return palette
    }

    // MARK: Layout

    public func layout(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> LaidBlock {
        let row = PhoneChatRowID(item)
        var out = Out(context: context)
        switch row.style {
        case .prompt: prompt(block, item, row, &out)
        case .image: image(block, item, row, &out)
        case .answer: answer(block, item, row, &out)
        case .session: session(block, item, row, &out)
        case .thought: thought(block, item, row, &out)
        case .tool, .group, .line, .worked, .files: toolRow(block, item, row, &out)
        case .edit: edit(block, item, row, &out)
        case .actions: actions(block, item, row, &out)
        case .file: fileChip(block, item, row, &out)
        case .working: working(block, item, row, &out)
        case .question: question(block, item, row, &out)
        }
        return out.finish()
    }

    public func estimate(_ block: Block, item: TranscriptItem, context: BlockLayoutContext) -> Double {
        let row = PhoneChatRowID(item)
        let first = block.flags.contains(.firstInItem)
        let gap: Double = first ? Double(row.gap) : 0
        let width = Double(context.width - 40)
        let bytes = Double(max(0, Int(block.end) - Int(block.start)))
        switch row.style {
        case .prompt:
            let columns = max(1, (width * 0.8 - 32) / 8.6)
            return gap + (first ? 11 : 0) + (block.flags.contains(.lastInItem) ? 11 : 0)
                + ceil(bytes / columns + 1) * Double(bodyLine + 4)
        case .image: return gap + 150
        case .session: return first ? gap + 8 + Double(footnoteLine) + 20 : 0
        case .thought: return first ? gap + 32 : (item.status == .running ? ceil(bytes / (width / 7.5) + 1) * Double(subheadlineLine) : 0)
        case .tool, .group, .line, .worked:
            return block.kind == .toolHeader ? gap + 32 : (block.kind == .toolLine ? Double(footnoteLine) : 0)
        case .files: return block.kind == .toolHeader ? gap + 48 : (block.kind == .toolLine ? 44 : 0)
        case .actions: return block.kind == .toolHeader ? gap + 44 : 0
        case .file: return block.kind == .toolHeader ? gap + 56 : 0
        case .working: return block.kind == .toolHeader ? gap + 28 : 0
        case .question: return block.kind == .toolHeader ? gap + 80 : 54
        case .edit:
            if block.kind == .toolHeader { return gap + 44 }
            return Double(monoLine) + (block.flags.contains(.lastInItem) ? 16 : 0)
        case .answer:
            switch block.kind {
            case .codeLine:
                var height = Double(monoLine + codeSize * 0.46)
                if block.flags.contains(.firstInGroup) { height += (first ? gap : 12) + 44 }
                if block.flags.contains(.lastInGroup) { height += 16 }
                return height
            case .rule: return (first ? gap : 12) + 8.33
            case .heading: return (first ? gap : 12) + 6 + Double(bodyLine + 5)
            case .table:
                let rows = Double(TextLayoutEngine.newlines(in: block, item: item))
                return (first ? gap : 12) + rows * Double(subheadlineLine + 25)
            default:
                let columns = max(1, width / 8.4)
                return (first ? gap : (block.kind == .listItem ? 8 : 12)) + ceil(bytes / columns + 0.5) * Double(bodyLine + 5)
            }
        }
    }

    // MARK: Pieces

    /// What one block draws, gathered while laying it out.
    struct Out {
        let context: BlockLayoutContext
        var glyphs: [PlacedGlyph] = []
        var rects: [PlacedRect] = []
        var back: [PlacedRect] = []
        var icons: [PlacedIcon] = []
        var lines: [LaidLine] = []
        var text = ""
        var links: [String] = []
        var linkRanges: [(NSRange, Int)] = []
        var imageFrame: CGRect?
        var controls: [PlacedControl] = []
        var height: CGFloat = 0

        var left: CGFloat { 20 }
        var width: CGFloat { max(40, context.width - 40) }

        /// Adds a text layout's glyphs; `selectable` also adds its lines and text (one selectable text per block).
        mutating func add(_ layout: TextLayout, selectable: Bool = true) {
            glyphs += layout.glyphs
            rects += layout.rects
            // Links are underlined, as UIKit's `ChatInlineText` draws them, and so is inline code that names a file
            // (UIKit links it: `MarkdownFilePath`).
            var underlined = layout.linkRanges.map(\.0)
            let string = layout.string
            string.enumerateAttribute(PhoneChatPresenter.inlineCodeKey, in: NSRange(location: 0, length: string.length)) { value, range, _ in
                guard value != nil, PhoneChatPresenter.isFilePath((string.string as NSString).substring(with: range)) else { return }
                underlined.append(range)
            }
            for range in underlined {
                for line in layout.lines {
                    let start = max(range.location, line.range.location)
                    let end = min(range.location + range.length, line.range.location + line.range.length)
                    guard start < end else { continue }
                    let x0 = CTLineGetOffsetForStringIndex(line.line, start, nil)
                    let x1 = CTLineGetOffsetForStringIndex(line.line, end, nil)
                    rects.append(PlacedRect(rect: CGRect(x: line.origin.x + x0, y: line.origin.y + 1.5, width: max(0, x1 - x0), height: 1),
                                            color: ColorRole.text.rawValue))
                }
            }
            guard selectable else { return }
            let base = (text as NSString).length
            for var line in layout.lines {
                line.range.location += base
                lines.append(line)
            }
            let linkBase = links.count
            links += layout.links
            for (range, index) in layout.linkRanges {
                linkRanges.append((NSRange(location: range.location + base, length: range.length), index + linkBase))
            }
            text += layout.string.string
        }

        /// A tappable region (block coordinates): `action` goes to the host's `onControl`, `label` to VoiceOver.
        mutating func control(_ rect: CGRect, _ action: String, _ label: String, radius: Float = 10) {
            controls.append(PlacedControl(rect: rect, action: action, label: label, radius: radius, pressed: Color.pressed))
        }

        /// Drops glyphs whose left edge is past `x` (unwrapped code and diff lines end at their card's edge).
        mutating func clipGlyphs(rightOf x: CGFloat) {
            glyphs.removeAll { CGFloat($0.x) > x }
        }

        func finish() -> LaidBlock {
            LaidBlock(height: ceil(height), glyphs: glyphs, rects: back + rects, icons: icons, lines: lines, text: text,
                      links: links, linkRanges: linkRanges, imageFrame: imageFrame, controls: controls)
        }
    }

    func builder(_ text: String, _ font: CTFont, _ color: ColorIndex) -> DisplayBuilder {
        var builder = DisplayBuilder()
        builder.append(text, font: font, color: color)
        return builder
    }

    /// `text`, then `gap` points of room: CoreText's kern spaces every character of its run, so it goes on the last.
    func append(_ b: inout DisplayBuilder, _ text: String, _ font: CTFont, _ color: ColorIndex, gap: CGFloat) {
        guard let last = text.last else { return }
        let head = String(text.dropLast())
        if !head.isEmpty { b.append(head, font: font, color: color) }
        b.append(String(last), font: font, color: color, kern: gap)
    }

    /// UIKit's counts: `+N` and `−M` in footnote medium digits, 4 pt apart.
    private func appendCounts(_ b: inout DisplayBuilder, _ added: String, _ removed: String) {
        let digits = UIFont.monospacedDigitSystemFont(ofSize: CTFontGetSize(footnote), weight: .medium) as CTFont
        if !added.isEmpty { append(&b, added, digits, Color.added, gap: 4) }
        if !removed.isEmpty { b.append(removed, font: digits, color: Color.removed) }
    }

    func measure(_ text: String, _ font: CTFont) -> CGFloat {
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
        ]) as CFAttributedString)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    /// `text` cut at the tail with an ellipsis to fit `maxWidth` in `font`.
    func truncated(_ text: String, _ font: CTFont, _ maxWidth: CGFloat) -> String {
        guard maxWidth > 0 else { return "" }
        if measure(text, font) <= maxWidth { return text }
        let characters = Array(text)
        var low = 0, high = characters.count
        while low < high {
            let mid = (low + high + 1) / 2
            if measure(String(characters[0..<mid]) + "\u{2026}", font) <= maxWidth { low = mid } else { high = mid - 1 }
        }
        return String(characters[0..<low]) + "\u{2026}"
    }

    private func style(base: CTFont) -> MarkdownTextStyle {
        let bold = CTFontCreateCopyWithSymbolicTraits(base, 0, nil, .traitBold, .traitBold) ?? base
        let italic = CTFontCreateCopyWithSymbolicTraits(base, 0, nil, .traitItalic, .traitItalic) ?? base
        let boldItalic = CTFontCreateCopyWithSymbolicTraits(base, 0, nil, [.traitBold, .traitItalic], [.traitBold, .traitItalic]) ?? base
        let code = UIFont.monospacedSystemFont(ofSize: CTFontGetSize(base), weight: .regular) as CTFont
        return MarkdownTextStyle(body: base, bold: bold, italic: italic, boldItalic: boldItalic, code: code,
                                 text: Color.label, secondary: Color.secondary, link: Color.label, codeText: Color.label)
    }

    private var bodyStyle: MarkdownTextStyle {
        MarkdownTextStyle(body: body, bold: bodyBold, italic: bodyItalic, boldItalic: bodyBoldItalic, code: bodyMono,
                          text: Color.label, secondary: Color.secondary, link: Color.label, codeText: Color.label)
    }

    private static let inlineCode = InlineCodeStyle(background: Color.fill, radius: 0, padX: 0, padY: 0)

    /// One slice of a card that spans several blocks (a code fence, a diff, a bubble): its fill, and its border as
    /// an outer fill under an inset inner one, so the blocks' seams draw no line.
    func cardSlice(_ out: inout Out, x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat, first: Bool,
                           last: Bool, fill: ColorIndex, border: ColorIndex?, radius: CGFloat) {
        var corners: UInt8 = 0
        if first { corners |= 3 }
        if last { corners |= 12 }
        let frame = CGRect(x: x, y: y, width: width, height: height)
        guard let border else {
            let overlap: CGFloat = first ? 0 : 1
            out.back.append(PlacedRect(rect: CGRect(x: x, y: y - overlap, width: width, height: height + overlap), color: fill,
                                       radius: Float(radius), corners: corners))
            return
        }
        let inset: CGFloat = 0.5
        out.back.append(PlacedRect(rect: frame, color: border, radius: Float(radius), corners: corners))
        // A slice's fill reaches 1 pt into the slice above: each rect's edges are antialiased, and two half-covered
        // edges meeting showed the border through as a line between every slice.
        let overlap: CGFloat = first ? 0 : 1
        let inner = CGRect(x: x + inset, y: y + (first ? inset : 0) - overlap, width: width - 2 * inset,
                           height: height - (first ? inset : 0) - (last ? inset : 0) + overlap)
        out.back.append(PlacedRect(rect: inner, color: fill,
                                   radius: Float(radius - inset), corners: corners))
    }

    private func bytes(_ item: TranscriptItem, _ block: Block) -> String {
        let start = Int(block.start), end = min(Int(block.end), item.text.count)
        guard start < end else { return "" }
        return String(decoding: item.text[start..<end], as: UTF8.self)
    }

    // MARK: The person's prompt: a trailing bubble

    private func prompt(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        let first = block.flags.contains(.firstInItem), last = block.flags.contains(.lastInItem)
        let continuation = block.kind == .listItem || block.kind == .codeLine
        var top: CGFloat = first ? row.gap : (continuation ? 0 : bodyLine + 4)
        let bubbleMax = min(out.width * 0.8, 560)
        let textMax = bubbleMax - 32
        if first { top += 11 }
        var text = bytes(item, block)
        if block.kind == .listItem { text = text.trimmingCharacters(in: .newlines) }
        let layout = TextLayoutEngine.layout(builder(text, body, Color.label), fonts: out.context.fonts, left: 0, top: top,
                                             width: textMax, lineHeight: .fixed(bodyLine + 4))
        // One block: the bubble hugs its text. Several: each slice is the widest bubble, so they line up.
        let single = first && last
        let bubbleWidth = single ? min(bubbleMax, ceil(layout.maxLineWidth) + 32) : bubbleMax
        let bubbleX = out.left + out.width - bubbleWidth
        var placed = layout
        placed.offset(dx: bubbleX + 16, dy: 0)
        out.add(placed)
        let bottom = layout.bottom + (last ? 11 : 0)
        let sliceTop = first ? row.gap : 0
        cardSlice(&out, x: bubbleX, y: sliceTop, width: bubbleWidth, height: bottom - sliceTop, first: first, last: last,
                  fill: Color.bubble, border: nil, radius: 20)
        out.height = bottom
    }

    /// A prompt's image: at most 200 by 150, its aspect kept (the renderer stretches the texture to the frame).
    private func image(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        let size = item.imageSize.width > 0 && item.imageSize.height > 0 ? item.imageSize : CGSize(width: 200, height: 150)
        let scale = min(200 / size.width, 150 / size.height)
        let frame = CGSize(width: max(40, size.width * scale), height: max(40, size.height * scale))
        let top = row.gap
        let rect: CGRect
        if item.role == .user {
            rect = CGRect(x: out.left + out.width - frame.width, y: top, width: frame.width, height: frame.height)
        } else {
            rect = CGRect(x: out.left, y: top, width: frame.width, height: frame.height)
        }
        out.back.append(PlacedRect(rect: rect, color: Color.fill, radius: 16))
        out.imageFrame = rect
        out.text = String(decoding: item.text, as: UTF8.self)
        if item.role == .user { out.control(rect, "open", out.text.isEmpty ? "Image" : out.text, radius: 16) }
        out.height = rect.maxY
    }

    // MARK: The agent's answer: markdown

    private func answer(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        let first = block.flags.contains(.firstInItem)
        let gapAbove: CGFloat = first ? row.gap : (block.kind == .listItem ? 8 : 12)
        let fonts = out.context.fonts
        let range = Int(block.start)..<min(Int(block.end), item.text.count)
        item.text.withUnsafeBufferPointer { bytes in
            switch block.kind {
            case .paragraph:
                var b = DisplayBuilder()
                InlineMarkdown.append(bytes, range, style: bodyStyle, color: Color.label, into: &b)
                let layout = TextLayoutEngine.layout(b, fonts: fonts, left: out.left, top: gapAbove, width: out.width,
                                                     lineHeight: .fixed(bodyLine + 5), inlineCode: Self.inlineCode)
                out.add(layout)
                out.height = layout.bottom
            case .heading:
                var start = range.lowerBound
                while start < range.upperBound, bytes[start] == 32 || bytes[start] == UInt8(ascii: "#") { start += 1 }
                let level = max(1, min(6, Int(block.meta)))
                let font = level == 1 ? title3Bold : (level == 2 ? headlineSemibold : subheadlineBold)
                let lift: CGFloat = level <= 2 ? 6 : 2
                var b = DisplayBuilder()
                InlineMarkdown.append(bytes, start..<range.upperBound, style: style(base: font), base: font, color: Color.label, into: &b)
                let lineHeight = ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)) + 5
                let layout = TextLayoutEngine.layout(b, fonts: fonts, left: out.left, top: gapAbove + lift, width: out.width,
                                                     lineHeight: .fixed(lineHeight), inlineCode: Self.inlineCode)
                out.add(layout)
                out.height = layout.bottom
            case .listItem:
                var start = range.lowerBound
                var spaces = 0
                while start < range.upperBound, bytes[start] == 32 || bytes[start] == 9 { spaces += bytes[start] == 9 ? 4 : 1; start += 1 }
                var markerEnd = start
                while markerEnd < range.upperBound, bytes[markerEnd] != 32 { markerEnd += 1 }
                let depth = CGFloat(block.meta)
                let ordered = block.flags.contains(.ordered)
                var textStart = min(markerEnd + 1, range.upperBound)
                // Task items: `[ ]` and `[x]`.
                var task: Bool?
                if textStart + 3 <= range.upperBound, bytes[textStart] == UInt8(ascii: "["), bytes[textStart + 2] == UInt8(ascii: "]") {
                    let mark = bytes[textStart + 1]
                    if mark == 32 || mark == UInt8(ascii: "x") || mark == UInt8(ascii: "X") {
                        task = mark != 32
                        textStart = min(textStart + 4, range.upperBound)
                    }
                }
                let marker = ordered
                    ? String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<markerEnd]), as: UTF8.self)
                    : (depth == 0 ? "\u{2022}" : "\u{25E6}")
                let lead = depth * 20 + 4
                let markerFont = ordered ? (UIFont.monospacedDigitSystemFont(ofSize: CTFontGetSize(body), weight: .regular) as CTFont) : body
                let markerWidth = max(14, measure(marker, markerFont))
                let textX = out.left + lead + markerWidth + 8
                var b = DisplayBuilder()
                InlineMarkdown.append(bytes, textStart..<range.upperBound, style: bodyStyle, color: Color.label, into: &b)
                // UIKit's item hugs its drawn lines: 5 pt between lines and none after the last, so the 5 pt band is
                // split around each line and the item ends 2.5 pt into its last band.
                let layout = TextLayoutEngine.layout(b, fonts: fonts, left: textX, top: gapAbove - 2.5,
                                                     width: out.left + out.width - textX,
                                                     lineHeight: .fixed(bodyLine + 5), inlineCode: Self.inlineCode)
                out.add(layout)
                let firstLine = layout.lines.first
                let lineTop = firstLine?.top ?? gapAbove
                if let task {
                    let side = CTFontGetSize(subheadline)
                    let iconTop = lineTop + (bodyLine + 5 - side) / 2
                    out.icons.append(PlacedIcon(rect: CGRect(x: out.left + lead + markerWidth - side, y: iconTop, width: side, height: side),
                                                name: task ? "checkmark.square.fill" : "square",
                                                color: task ? Color.success : Color.secondary))
                } else {
                    var m = TextLayoutEngine.layout(builder(marker, markerFont, Color.secondary), fonts: fonts, left: 0,
                                                    top: lineTop, width: 200, lineHeight: .fixed(bodyLine + 5), wrap: false)
                    m.offset(dx: out.left + lead + markerWidth - m.maxLineWidth, dy: 0)
                    out.add(m, selectable: false)
                }
                out.height = layout.bottom - 2.5
            case .quote:
                var b = DisplayBuilder()
                var lineStart = range.lowerBound
                var firstLine = true
                while lineStart < range.upperBound {
                    var lineEnd = lineStart
                    while lineEnd < range.upperBound, bytes[lineEnd] != 10 { lineEnd += 1 }
                    var s = lineStart
                    while s < lineEnd, bytes[s] == 32 { s += 1 }
                    if s < lineEnd, bytes[s] == UInt8(ascii: ">") { s += 1 }
                    if s < lineEnd, bytes[s] == 32 { s += 1 }
                    if !firstLine { b.append("\n", font: body, color: Color.secondary) }
                    InlineMarkdown.append(bytes, s..<lineEnd, style: bodyStyle, color: Color.secondary, into: &b)
                    firstLine = false
                    lineStart = lineEnd + 1
                }
                let layout = TextLayoutEngine.layout(b, fonts: fonts, left: out.left + 15, top: gapAbove, width: out.width - 15,
                                                     lineHeight: .fixed(bodyLine + 5), inlineCode: Self.inlineCode)
                out.add(layout)
                out.back.append(PlacedRect(rect: CGRect(x: out.left, y: gapAbove, width: 3, height: layout.bottom - gapAbove),
                                           color: Color.separator, radius: 1.5))
                out.height = layout.bottom
            case .rule:
                out.back.append(PlacedRect(rect: CGRect(x: out.left, y: gapAbove + 4, width: out.width, height: 1.0 / 3),
                                           color: Color.separator))
                out.height = gapAbove + 8.33
            case .table:
                table(bytes, range, top: gapAbove, &out)
            case .codeLine:
                codeLine(bytes, range, block, top: gapAbove, &out)
            case .image:
                image(block, item, row, &out)
            case .toolHeader, .toolLine, .toolMore, .diffLine:
                out.height = 0
            }
        }
    }

    /// UIKit's `MarkdownTableView`: each column's text 72...236 pt wide (its widest cell), 12 pt either side, 10 pt
    /// above and below; lines of the cell font's height 5 pt apart; the separator row's alignments; a hairline
    /// between rows.
    private func table(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, top: CGFloat, _ out: inout Out) {
        enum Align { case leading, center, trailing }
        var rows: [[String]] = []
        var aligns: [Align] = []
        var lineStart = range.lowerBound
        while lineStart < range.upperBound {
            var lineEnd = lineStart
            while lineEnd < range.upperBound, bytes[lineEnd] != 10 { lineEnd += 1 }
            let line = String(decoding: UnsafeBufferPointer(rebasing: bytes[lineStart..<lineEnd]), as: UTF8.self)
            var cells = line.split(separator: "|", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
            if cells.first == "" { cells.removeFirst() }
            if cells.last == "" { cells.removeLast() }
            let separator = !cells.isEmpty && cells.allSatisfy { !$0.isEmpty && $0.allSatisfy { $0 == "-" || $0 == ":" } }
            if separator {
                aligns = cells.map { cell in
                    let l = cell.hasPrefix(":"), r = cell.hasSuffix(":")
                    return l && r ? .center : (r ? .trailing : .leading)
                }
            } else {
                rows.append(cells)
            }
            lineStart = lineEnd + 1
        }
        let columns = rows.map(\.count).max() ?? 0
        var widths = [CGFloat](repeating: 72, count: columns)
        for (r, row) in rows.enumerated() {
            for (c, cell) in row.enumerated() {
                widths[c] = max(widths[c], min(236, ceil(measure(cell, r == 0 ? subheadlineSemibold : subheadline))))
            }
        }
        var y = top
        let right = out.left + out.width
        let tableWidth = widths.reduce(0) { $0 + $1 + 24 }
        for (r, row) in rows.enumerated() {
            if r > 0 {
                out.back.append(PlacedRect(rect: CGRect(x: out.left, y: y, width: min(out.width, tableWidth), height: 1.0 / 3),
                                           color: Color.separator))
                y += 1.0 / 3
            }
            var x = out.left
            let font = r == 0 ? subheadlineSemibold : subheadline
            let line = (CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)) * 3
            let base = line.rounded(.up) / 3
            var rowBottom = y + 20 + base
            for c in 0..<columns where x < right {
                let cell = c < row.count ? row[c] : ""
                var b = DisplayBuilder()
                let cellBytes = Array(cell.utf8)
                cellBytes.withUnsafeBufferPointer { buffer in
                    InlineMarkdown.append(buffer, 0..<buffer.count, style: style(base: font), base: r == 0 ? font : nil,
                                          color: Color.label, into: &b)
                }
                if b.utf16Length == 0 { b.append(" ", font: font, color: Color.label) }
                var layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: x + 12, top: y + 10 - 2.5,
                                                     width: widths[c], lineHeight: .fixed(base + 5))
                let align = c < aligns.count ? aligns[c] : .leading
                if align != .leading, layout.lines.count == 1 {
                    let room = widths[c] - layout.maxLineWidth
                    layout.offset(dx: align == .trailing ? room : room / 2, dy: 0)
                }
                out.add(layout, selectable: c == 0)
                rowBottom = max(rowBottom, layout.bottom - 2.5 + 10)
                x += widths[c] + 24
            }
            out.clipGlyphs(rightOf: right)
            y = rowBottom
        }
        out.height = y
    }

    /// UIKit's name for a fence's tag (`ChatNativeLayout.displayLanguage`).
    private static func languageName(_ tag: String) -> String {
        switch tag.lowercased() {
        case "": "Code"
        case "swift": "Swift"
        case "py", "python": "Python"
        case "ts", "typescript": "TypeScript"
        case "js", "javascript": "JavaScript"
        case "rs", "rust": "Rust"
        case "sh", "bash": "Bash"
        case "json": "JSON"
        case "yaml": "YAML"
        case "toml": "TOML"
        case "tsx": "TSX"
        case "md": "Markdown"
        default: tag.capitalized
        }
    }

    /// A patch line's color (`ChatNativeLayout.codeText`): by its marker, whole.
    private static func patchColor(_ line: ArraySlice<UInt8>) -> ColorIndex {
        func starts(_ prefix: String) -> Bool { line.starts(with: prefix.utf8) }
        if starts("+++") || starts("---") || starts("diff ") || starts("index ") { return Color.tertiary }
        if starts("@@") { return Color.function }
        return starts("+") ? Color.added : starts("-") ? Color.removed : Color.label
    }

    /// One line of a code fence, in its card: a 40 pt header (glyph, language, copy) over the fence's first line,
    /// SF Mono 13 with UIKit's 0.46 em line spacing, 16 pt in, unwrapped (cut at the card's edge).
    private func codeLine(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>, _ block: Block, top: CGFloat,
                          _ out: inout Out) {
        let firstLine = block.flags.contains(.firstInGroup)
        let lastLine = block.flags.contains(.lastInGroup)
        let language = CodeLanguage(rawValue: block.meta) ?? .plain
        let cardTop: CGFloat = firstLine ? top : 0
        // A capped fence's foot (`codeFoot`, the line the chat puts after the lines it keeps): "Show all N lines"
        // centred in the rest of the card's 480 pt.
        if !firstLine, lastLine, let (total, kept) = Self.parseCodeFoot(bytes, range) {
            let foot = max(48, codeCapHeight - 44 - CGFloat(kept) * codePitch)
            var label = TextLayoutEngine.layout(builder("Show all \(total) lines", subheadlineSemibold, Color.accent),
                                                fonts: out.context.fonts, left: 0, top: foot - 48, width: out.width,
                                                lineHeight: .fixed(48), wrap: false)
            label.offset(dx: out.left + (out.width - label.maxLineWidth) / 2, dy: 0)
            out.add(label, selectable: false)
            out.control(CGRect(x: out.left, y: foot - 48, width: out.width, height: 48), "showAllCode", "Show all \(total) lines",
                        radius: 0)
            cardSlice(&out, x: out.left, y: 0, width: out.width, height: foot, first: false, last: true,
                      fill: Color.codeBackground, border: Color.border, radius: 20)
            out.height = foot
            return
        }
        var y: CGFloat = cardTop
        let x = out.left, width = out.width
        if firstLine {
            let tag = out.context.fence?.tag ?? ""
            let shell = ["bash", "sh", "shell", "zsh", "console"].contains(tag.lowercased())
            let glyph = language == .diff ? "plus.forwardslash.minus" : shell ? "terminal" : "chevron.left.forwardslash.chevron.right"
            out.icons.append(PlacedIcon(rect: CGRect(x: x + 16, y: y + 13.5, width: 16, height: 13), name: glyph, color: Color.secondary))
            let label = TextLayoutEngine.layout(builder(Self.languageName(tag), footnoteMedium, Color.secondary),
                                                fonts: out.context.fonts, left: x + 38, top: y, width: width - 90,
                                                lineHeight: .fixed(40), wrap: false)
            out.add(label, selectable: false)
            out.icons.append(PlacedIcon(rect: CGRect(x: x + width - 46 + 15, y: y + 13.5, width: 14, height: 13),
                                        name: "doc.on.doc", color: Color.secondary))
            out.control(CGRect(x: x + width - 46, y: y, width: 46, height: 40), "copyCode", "Copy code", radius: 12)
            y += 44
        }
        var b = DisplayBuilder()
        let tokens = SyntaxHighlighter.tokens(bytes, range, language: language)
        if range.isEmpty {
            b.append(" ", font: mono, color: Color.label)
        } else if tokens.isEmpty {
            b.append(String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
                .replacingOccurrences(of: "\t", with: "    "), font: mono,
                     color: language == .diff ? Self.patchColor(ArraySlice(UnsafeBufferPointer(rebasing: bytes[range]))) : Color.label)
        } else {
            var cursor = range.lowerBound
            for (tokenRange, role) in tokens {
                if tokenRange.lowerBound > cursor { b.append(bytes: bytes, cursor..<tokenRange.lowerBound, font: mono, color: Color.label) }
                b.append(bytes: bytes, tokenRange, font: mono, color: role.rawValue)
                cursor = tokenRange.upperBound
            }
            if cursor < range.upperBound { b.append(bytes: bytes, cursor..<range.upperBound, font: mono, color: Color.label) }
        }
        let layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: x + 16, top: y, width: width - 32,
                                             lineHeight: .fixed(monoLine + codeSize * 0.46), wrap: false)
        out.add(layout)
        out.clipGlyphs(rightOf: x + width - 16 - CTFontGetSize(mono) * 0.5)
        let bottom = layout.bottom + (lastLine ? 16 : 0)
        cardSlice(&out, x: x, y: cardTop, width: width, height: bottom - cardTop, first: firstLine, last: lastLine,
                  fill: Color.codeBackground, border: Color.border, radius: 20)
        out.height = bottom
    }

    /// UIKit's code card cap: 480 pt in all.
    private let codeCapHeight: CGFloat = 480
    private var codePitch: CGFloat { monoLine + codeSize * 0.46 }

    /// The inline-code attribute the core's builder sets (`TranscriptAttribute.inlineCode`).
    static var inlineCodeKey: NSAttributedString.Key { NSAttributedString.Key("cmux.inlineCode") }
    private static let filePathPattern = try? NSRegularExpression(
        pattern: #"^(?:~|\.{1,2})?/?(?:[A-Za-z0-9_.@+\-]+/)*[A-Za-z0-9_@+\-][A-Za-z0-9_.@+\-]*\.([A-Za-z][A-Za-z0-9]{0,7})(?::\d+(?::\d+)?)?$"#)
    private static let fileExtensions: Set<String> = [
        "swift", "rs", "zig", "c", "h", "m", "mm", "cpp", "hpp", "go", "py", "js", "mjs", "cjs", "ts", "tsx", "jsx", "sh", "zsh",
        "toml", "json", "yml", "yaml", "css", "scss", "sql", "rb", "java", "kt", "md", "markdown", "txt", "log", "csv", "html", "htm",
        "svg", "png", "jpg", "jpeg", "gif", "heic", "webp", "mp4", "mov", "m4v", "webm", "m4a", "mp3", "wav", "pdf", "docx", "xlsx",
        "pptx", "pages", "numbers", "keynote", "rtf", "xml", "plist", "lock", "diff", "patch", "proto", "graphql", "vue", "svelte",
    ]

    /// UIKit's `MarkdownFilePath` test: a path with a known extension (a bare `name.ext` only when it cannot be code).
    static func isFilePath(_ text: String) -> Bool {
        guard text.count <= 300, !text.contains("://"), let pattern = filePathPattern,
              let match = pattern.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)),
              match.range(at: 1).location != NSNotFound else { return false }
        let ext = (text as NSString).substring(with: match.range(at: 1)).lowercased()
        let ambiguous: Set<String> = ["log", "json", "m", "h", "c", "rs", "go", "py", "js", "ts", "css", "lock", "xml"]
        return text.contains("/") || (fileExtensions.contains(ext) && !ambiguous.contains(ext))
    }

    /// The line a capped fence ends with: `codeFoot` then `total kept`.
    public static let codeFoot = "\u{1F}show-all "

    /// UIKit's cap on a fence of `lineCount` lines (13 pt mono at 1.46 em plus 20 pt past 480 pt): the lines the
    /// card keeps, or nil when the fence fits.
    public func cappedCodeLines(_ lineCount: Int) -> Int? {
        guard CGFloat(lineCount) * codeSize * 1.46 + 20 > codeCapHeight else { return nil }
        return max(1, Int((codeCapHeight - 44 - 48) / codePitch))
    }

    private static func parseCodeFoot(_ bytes: UnsafeBufferPointer<UInt8>, _ range: Range<Int>) -> (Int, Int)? {
        guard range.count > 2, bytes[range.lowerBound] == 0x1F else { return nil }
        let line = String(decoding: UnsafeBufferPointer(rebasing: bytes[range]), as: UTF8.self)
        guard line.hasPrefix(codeFoot) else { return nil }
        let numbers = line.dropFirst(codeFoot.count).split(separator: " ").compactMap { Int($0) }
        guard numbers.count == 2 else { return nil }
        return (numbers[0], numbers[1])
    }

    // MARK: Quiet lines: the session line, thoughts, tool rows

    private func session(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        guard block.flags.contains(.firstInItem) else { return }
        let text = String(decoding: item.text, as: UTF8.self)
        var layout = TextLayoutEngine.layout(builder(text, footnote, Color.tertiary), fonts: out.context.fonts, left: 0,
                                             top: row.gap + 8, width: out.width, lineHeight: .fixed(footnoteLine), wrap: false)
        layout.offset(dx: out.left + (out.width - layout.maxLineWidth) / 2, dy: 0)
        out.add(layout)
        out.height = layout.bottom + 20
    }

    /// A 32 pt row: an icon in an 18 pt column, words from x 26 in subheadline, a trailing chevron or the running dots.
    private func headerRow(_ out: inout Out, top: CGFloat, icon: String?, iconColor: ColorIndex, verb: String,
                           verbFont: CTFont, verbColor: ColorIndex, object: String?, trailing: String?,
                           chevron: String?, running: Bool) {
        let x = out.left, rowHeight: CGFloat = 32
        if let icon {
            out.icons.append(PlacedIcon(rect: CGRect(x: x + 1, y: top + (rowHeight - 16) / 2, width: 16, height: 16), name: icon, color: iconColor))
        }
        var right = x + out.width
        if running {
            for i in 0..<3 {
                let d: CGFloat = 3
                out.back.append(PlacedRect(rect: CGRect(x: right - 14 + CGFloat(i) * 5, y: top + rowHeight / 2 - d / 2, width: d, height: d),
                                           color: Color.secondary, radius: Float(d / 2)))
            }
            right -= 22
        } else if let chevron {
            out.icons.append(PlacedIcon(rect: CGRect(x: right - 9, y: top + (rowHeight - 11) / 2, width: 9, height: 11), name: chevron,
                                        color: Color.tertiary))
            right -= 17
        }
        if let trailing, !trailing.isEmpty {
            let digits = UIFont.monospacedDigitSystemFont(ofSize: CTFontGetSize(footnote), weight: .regular) as CTFont
            var t = TextLayoutEngine.layout(builder(trailing, digits, Color.tertiary), fonts: out.context.fonts, left: 0, top: top,
                                            width: 200, lineHeight: .fixed(rowHeight), wrap: false)
            t.offset(dx: right - t.maxLineWidth, dy: 0)
            out.add(t, selectable: false)
            right -= t.maxLineWidth + 8
        }
        let textX = x + 26
        let available = max(0, right - textX)
        let verbText = truncated(verb, verbFont, available)
        var b = DisplayBuilder()
        if object == nil { b.append(verbText, font: verbFont, color: verbColor) } else { append(&b, verbText, verbFont, verbColor, gap: 8) }
        if let object, !object.isEmpty {
            let left = available - measure(verbText, verbFont) - 8
            let cut = truncated(object, mono15, left)
            if !cut.isEmpty { b.append(cut, font: mono15, color: Color.secondary) }
        }
        let layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: textX, top: top, width: available + 40,
                                             lineHeight: .fixed(rowHeight), wrap: false)
        out.add(layout)
    }

    private func thought(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        let live = item.status == .running
        var y: CGFloat = 0
        if block.flags.contains(.firstInItem) {
            let title = item.title.isEmpty ? (live ? "Thinking" : "Thought") : item.title
            headerRow(&out, top: row.gap, icon: row.symbol ?? "brain", iconColor: Color.secondary, verb: title,
                      verbFont: subheadline, verbColor: Color.secondary, object: nil, trailing: nil,
                      chevron: live || item.text.isEmpty ? nil : "chevron.right", running: false)
            y = row.gap + 32
            out.height = y
        }
        // While it thinks, its words show under the row, quiet; a finished thought is closed.
        guard live else { return }
        let range = Int(block.start)..<min(Int(block.end), item.text.count)
        item.text.withUnsafeBufferPointer { bytes in
            var b = DisplayBuilder()
            InlineMarkdown.append(bytes, range, style: style(base: subheadline), color: Color.secondary, into: &b)
            let layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: out.left + 26, top: y + 4,
                                                 width: out.width - 26, lineHeight: .fixed(subheadlineLine + 2),
                                                 inlineCode: Self.inlineCode)
            out.add(layout)
            out.height = layout.bottom
        }
    }

    private func toolRow(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        let parts = item.title.components(separatedBy: "\t")
        let failed = item.status == .failed
        let running = item.status == .running
        switch block.kind {
        case .toolHeader:
            let top = row.gap
            switch row.style {
            case .worked:
                let label = parts.first ?? ""
                var b = DisplayBuilder()
                b.append(label, font: subheadline, color: Color.secondary)
                let layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: out.left, top: top, width: out.width,
                                                     lineHeight: .fixed(32), wrap: false)
                out.add(layout)
                if let chevron = row.symbol {
                    out.icons.append(PlacedIcon(rect: CGRect(x: out.left + layout.maxLineWidth + 4, y: top + 10.5, width: 9, height: 11),
                                                name: chevron, color: Color.secondary))
                    // UIKit's 44 pt target, reaching into the gaps around the 32 pt line.
                    out.control(CGRect(x: out.left - 8, y: top - 6, width: out.width + 16, height: 44), "toggle", label)
                }
                out.height = top + 32
                if row.flags.contains("h") {
                    out.back.append(PlacedRect(rect: CGRect(x: out.left, y: top + 36, width: out.width, height: 1.0 / 3), color: Color.separator))
                    out.height = top + 36.5
                }
            case .files:
                // UIKit's edited-files card: a 48 pt header (glyph, "N files changed", counts, Review, chevron), a
                // hairline from 16 pt, then a 44 pt row per file.
                let height: CGFloat = 48
                let last = block.flags.contains(.lastInItem)
                cardSlice(&out, x: out.left, y: top, width: out.width, height: height + (last ? 0 : 1.0 / 3), first: true, last: last,
                          fill: Color.card, border: nil, radius: 20)
                out.icons.append(PlacedIcon(rect: CGRect(x: out.left + 16, y: top + 16, width: 16, height: 16),
                                            name: "plus.forwardslash.minus", color: Color.label))
                var b = DisplayBuilder()
                append(&b, parts.first ?? "", subheadlineSemibold, Color.label, gap: 8)
                appendCounts(&b, parts.count > 1 ? parts[1] : "", parts.count > 2 ? parts[2] : "")
                let layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: out.left + 40, top: top, width: out.width - 120,
                                                     lineHeight: .fixed(height), wrap: false)
                out.add(layout)
                var review = TextLayoutEngine.layout(builder("Review", subheadlineSemibold, Color.label), fonts: out.context.fonts,
                                                     left: 0, top: top, width: 100, lineHeight: .fixed(height), wrap: false)
                review.offset(dx: out.left + out.width - 16 - 9 - 8 - review.maxLineWidth, dy: 0)
                out.add(review, selectable: false)
                out.icons.append(PlacedIcon(rect: CGRect(x: out.left + out.width - 16 - 9, y: top + 18.5, width: 9, height: 11),
                                            name: "chevron.right", color: Color.tertiary))
                out.control(CGRect(x: out.left, y: top, width: out.width, height: height), "openDiff",
                            "\(parts.first ?? ""), \(parts.count > 1 ? parts[1] : "") \(parts.count > 2 ? parts[2] : ""). Review", radius: 20)
                if !last {
                    out.back.append(PlacedRect(rect: CGRect(x: out.left + 16, y: top + height, width: out.width - 16, height: 1.0 / 3),
                                               color: Color.separator))
                }
                out.height = top + height + (last ? 0 : 1.0 / 3)
            default:
                let icon = failed ? "exclamationmark.triangle.fill" : (row.symbol ?? (row.style == .group ? "square.stack.3d.down.right" : "puzzlepiece.extension"))
                let verb = parts.first ?? ""
                let object = row.style == .tool && parts.count > 1 ? parts[1] : nil
                let trailing = parts.count > 2 ? parts[2] : (row.style == .group && parts.count > 1 ? parts[1] : nil)
                let chevron: String? = row.style == .line ? nil : (row.flags.contains("o") ? "chevron.down" : "chevron.right")
                let asks = row.style == .line && row.flags.contains("c")
                headerRow(&out, top: top, icon: icon, iconColor: failed ? Color.danger : Color.secondary, verb: verb,
                          verbFont: row.style == .line && row.flags.contains("f") ? footnote : subheadline, verbColor: Color.secondary,
                          object: object, trailing: trailing, chevron: asks ? "chevron.right" : chevron, running: running && !asks)
                if row.style == .group {
                    out.control(CGRect(x: out.left - 8, y: top - 6, width: out.width + 16, height: 44), "toggle", verb)
                } else if asks {
                    // A permission whose choices left the composer's place (the person is typing): brings them back.
                    out.control(CGRect(x: out.left - 8, y: top - 6, width: out.width + 16, height: 44), "choices", "Allow or deny\u{2026}")
                }
                out.height = top + 32
            }
        case .toolLine where row.style == .files:
            fileRow(block, item, &out)
        case .toolLine:
            // A failure's words (or a fixture tool's output): under the row, quiet.
            let range = Int(block.start)..<min(Int(block.end), item.text.count)
            let text = String(decoding: item.text[range], as: UTF8.self)
            let font = row.style == .line ? footnote : mono
            let layout = TextLayoutEngine.layout(builder(text.isEmpty ? " " : text, font, failed ? Color.danger : Color.secondary),
                                                 fonts: out.context.fonts, left: out.left + 26, top: 0, width: out.width - 26,
                                                 lineHeight: .fixed((row.style == .line ? footnoteLine : monoLine) + 2), wrap: row.style == .line)
            out.add(layout)
            out.clipGlyphs(rightOf: out.left + out.width)
            out.height = layout.bottom
        case .toolMore:
            let layout = TextLayoutEngine.layout(builder("\(block.extra) more lines", footnote, Color.tertiary),
                                                 fonts: out.context.fonts, left: out.left + 26, top: 0, width: out.width - 26,
                                                 lineHeight: .fixed(footnoteLine + 4), wrap: false)
            out.add(layout, selectable: false)
            out.height = layout.bottom
        default:
            out.height = 0
        }
    }

    /// UIKit's `AnswerActionRow`: 44 pt targets from 14 pt left of the column, a 16 pt glyph centred in each, the
    /// duration at the trailing edge in footnote digits.
    private func actions(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        guard block.kind == .toolHeader else { out.height = 0; return }
        let top = row.gap, target: CGFloat = 44, glyph: CGFloat = 18
        var names = ["doc.on.doc", "square.and.arrow.up"]
        if row.flags.contains("r") { names.append("arrow.clockwise") }
        names.append("ellipsis")
        var x = out.left - 14
        for name in names {
            out.icons.append(PlacedIcon(rect: CGRect(x: x + (target - glyph) / 2, y: top + (target - glyph) / 2, width: glyph, height: glyph),
                                        name: name, color: Color.secondary))
            let (action, label) = switch name {
            case "doc.on.doc": ("copy", "Copy")
            case "square.and.arrow.up": ("share", "Share")
            case "arrow.clockwise": ("retry", "Retry")
            default: ("more", "More")
            }
            out.control(CGRect(x: x, y: top, width: target, height: target), action, label, radius: Float(target / 2))
            x += target
        }
        if !item.title.isEmpty {
            let digits = UIFont.monospacedDigitSystemFont(ofSize: CTFontGetSize(footnote), weight: .regular) as CTFont
            var t = TextLayoutEngine.layout(builder(item.title, digits, Color.tertiary), fonts: out.context.fonts, left: 0, top: top,
                                            width: 200, lineHeight: .fixed(target), wrap: false)
            t.offset(dx: out.left + out.width - t.maxLineWidth, dy: 0)
            out.add(t, selectable: false)
        }
        out.height = top + target
    }

    /// One file of the edited-files card (text line `a|m\tname\tfolder\t+N\t−M\tindex`): its glyph, the name in SF Mono,
    /// the folder in tertiary footnote, the counts at the trailing edge; 44 pt.
    private func fileRow(_ block: Block, _ item: TranscriptItem, _ out: inout Out) {
        let range = Int(block.start)..<min(Int(block.end), item.text.count)
        let parts = String(decoding: item.text[range], as: UTF8.self).components(separatedBy: "\t")
        let rowHeight: CGFloat = 44
        let last = block.flags.contains(.lastInItem)
        cardSlice(&out, x: out.left, y: 0, width: out.width, height: rowHeight, first: false, last: last,
                  fill: Color.card, border: nil, radius: 20)
        // The file's place in the card (the line carries it: a block is laid out from its own line alone).
        let index = parts.count > 5 ? parts[5] : "0"
        out.control(CGRect(x: out.left, y: 0, width: out.width, height: rowHeight), "openDiff:\(index)",
                    parts.count > 1 ? parts[1] : "File", radius: last ? 20 : 0)
        out.icons.append(PlacedIcon(rect: CGRect(x: out.left + 16 + 2, y: (rowHeight - 15) / 2, width: 14, height: 15),
                                    name: parts.first == "a" ? "doc.badge.plus" : "doc.text", color: Color.secondary))
        var counts = DisplayBuilder()
        appendCounts(&counts, parts.count > 3 ? parts[3] : "", parts.count > 4 ? parts[4] : "")
        var countLayout = TextLayoutEngine.layout(counts, fonts: out.context.fonts, left: 0, top: 0, width: 120,
                                                  lineHeight: .fixed(rowHeight), wrap: false)
        countLayout.offset(dx: out.left + out.width - 16 - countLayout.maxLineWidth, dy: 0)
        out.add(countLayout, selectable: false)
        let nameX = out.left + 16 + 18 + 10
        let available = out.width - 16 - countLayout.maxLineWidth - 4 - 10 - (nameX - out.left)
        let name = parts.count > 1 ? parts[1] : ""
        let folder = parts.count > 2 ? parts[2] : ""
        let nameWidth = min(measure(name, mono15), folder.isEmpty ? available : max(0, available - 10 - 36))
        var b = DisplayBuilder()
        let shownName = truncated(name, mono15, nameWidth)
        if folder.isEmpty {
            b.append(shownName, font: mono15, color: Color.label)
        } else {
            append(&b, shownName, mono15, Color.label, gap: 10)
            let room = available - measure(shownName, mono15) - 10
            b.append(Self.truncatedHead(folder, footnote, room, measure), font: footnote, color: Color.tertiary)
        }
        let layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: nameX, top: 0, width: available + 40,
                                             lineHeight: .fixed(rowHeight), wrap: false)
        out.add(layout)
        out.height = rowHeight
    }

    /// `text` cut from its head with an ellipsis to fit `width` (a folder's path keeps its end).
    private static func truncatedHead(_ text: String, _ font: CTFont, _ width: CGFloat,
                                      _ measure: (String, CTFont) -> CGFloat) -> String {
        if measure(text, font) <= width { return text }
        var low = 0, high = text.count
        while low < high {
            let mid = (low + high) / 2
            let candidate = "\u{2026}" + String(text.suffix(text.count - mid))
            if measure(candidate, font) <= width { high = mid } else { low = mid + 1 }
        }
        return low >= text.count ? "" : "\u{2026}" + String(text.suffix(text.count - low))
    }

    /// A prompt's file, as the sent bubble shows it: a 56 pt chip in the bubble's fill, the document glyph, the name
    /// (truncated) over its size.
    private func fileChip(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        guard block.kind == .toolHeader else { out.height = 0; return }
        let parts = item.title.components(separatedBy: "\t")
        let top = row.gap, width: CGFloat = 174, height: CGFloat = 56
        let x = out.left + out.width - width
        out.back.append(PlacedRect(rect: CGRect(x: x, y: top, width: width, height: height), color: Color.bubble, radius: 16))
        out.control(CGRect(x: x, y: top, width: width, height: height), "open", parts.first ?? "File", radius: 16)
        out.icons.append(PlacedIcon(rect: CGRect(x: x + 16, y: top + 17, width: 20, height: 22), name: "doc.text", color: Color.label))
        let textX = x + 52, room = width - 52 - 14
        var name = TextLayoutEngine.layout(builder(truncated(parts.first ?? "", subheadline, room), subheadline, Color.label),
                                           fonts: out.context.fonts, left: textX, top: top + 9, width: room,
                                           lineHeight: .fixed(subheadlineLine), wrap: false)
        name.offset(dx: 0, dy: 0)
        out.add(name)
        if parts.count > 1 {
            let caption = UIFont.preferredFont(forTextStyle: .caption1) as CTFont
            let size = TextLayoutEngine.layout(builder(parts[1], caption, Color.secondary), fonts: out.context.fonts, left: textX,
                                               top: name.bottom, width: room, lineHeight: .fixed(ceil(CTFontGetAscent(caption) + CTFontGetDescent(caption)) + 2),
                                               wrap: false)
            out.add(size, selectable: false)
        }
        out.height = top + height
    }

    /// UIKit's working line (`ChatRowView` `.working`): a 22 pt thinking indicator, 8 pt, the label in body
    /// (secondary), 6 pt, the elapsed time in footnote digits (tertiary); at least 28 pt tall.
    private func working(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        guard block.kind == .toolHeader else { out.height = 0; return }
        let parts = item.title.components(separatedBy: "\t")
        let top = row.gap, height: CGFloat = 28
        for i in 0..<3 {
            let d: CGFloat = 5
            out.back.append(PlacedRect(rect: CGRect(x: out.left + 2 + CGFloat(i) * 7.5, y: top + (height - d) / 2, width: d, height: d),
                                       color: Color.tertiary, radius: Float(d / 2)))
        }
        var b = DisplayBuilder()
        let label = parts.first ?? "Working"
        if parts.count > 1, !parts[1].isEmpty {
            append(&b, label, body, Color.secondary, gap: 6)
            let digits = UIFont.monospacedDigitSystemFont(ofSize: CTFontGetSize(footnote), weight: .regular) as CTFont
            b.append(parts[1], font: digits, color: Color.tertiary)
        } else {
            b.append(label, font: body, color: Color.secondary)
        }
        let layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: out.left + 30, top: top, width: out.width - 30,
                                             lineHeight: .fixed(height), wrap: false)
        out.add(layout)
        out.height = top + height
    }

    // MARK: An edit: one card per file

    /// The card's header (44 pt: pencil or new-file glyph, "Edited", the file's name in SF Mono, the counts, the open
    /// arrow), then each line in SF Mono 13 behind a 14 pt marker column (`+`, `−`), unwrapped, no backgrounds.
    private func edit(_ block: Block, _ item: TranscriptItem, _ row: PhoneChatRowID, _ out: inout Out) {
        let first = block.flags.contains(.firstInItem), last = block.flags.contains(.lastInItem)
        let x = out.left, width = out.width
        let top: CGFloat = first ? row.gap : 0
        var bottom = top
        let parts = item.title.components(separatedBy: "\t")
        switch block.kind {
        case .toolHeader:
            let created = parts.first == "Created"
            out.icons.append(PlacedIcon(rect: CGRect(x: x + 16, y: top + 15, width: 14, height: 14),
                                        name: created ? "doc.badge.plus" : "pencil", color: Color.secondary))
            var b = DisplayBuilder()
            append(&b, parts.first ?? "Edited", footnoteMedium, Color.secondary, gap: 6)
            let name = parts.count > 1 ? (parts[1] as NSString).lastPathComponent : ""
            let countsWidth: CGFloat = 80
            let nameRoom = width - 16 - 20 - measure(parts.first ?? "Edited", footnoteMedium) - 6 - countsWidth - 34
            append(&b, truncated(name, monoMedium, nameRoom), monoMedium, Color.label, gap: 6)
            appendCounts(&b, parts.count > 2 ? parts[2] : "", parts.count > 3 ? parts[3] : "")
            let layout = TextLayoutEngine.layout(b, fonts: out.context.fonts, left: x + 36, top: top, width: width - 60,
                                                 lineHeight: .fixed(44), wrap: false)
            out.add(layout)
            out.icons.append(PlacedIcon(rect: CGRect(x: x + width - 16 - 12, y: top + 16, width: 12, height: 12),
                                        name: "arrow.up.right", color: Color.secondary))
            out.control(CGRect(x: x, y: top, width: width, height: 44), "openDiff",
                        "\(parts.first ?? "Edited") \(name). Open diff", radius: 20)
            bottom = top + 44 + (last ? 4 : 0)
        case .diffLine:
            let range = Int(block.start)..<min(Int(block.end), item.text.count)
            let line = range.isEmpty ? "" : String(decoding: item.text[range], as: UTF8.self)
            if line.hasPrefix("@@") {
                let more = line.dropFirst(3)
                let layout = TextLayoutEngine.layout(builder("Show \(more)", footnoteSemibold, Color.label), fonts: out.context.fonts,
                                                     left: x + 16, top: top + 4, width: width - 32, lineHeight: .fixed(44), wrap: false)
                out.add(layout)
                out.control(CGRect(x: x, y: top, width: width, height: 44 + 4), "showAll", "Show \(more)", radius: 0)
                bottom = layout.bottom + 2
            } else {
                let marker = line.first
                let color: ColorIndex = marker == "+" ? Color.added : (marker == "-" ? Color.removed : Color.secondary)
                let shown = marker == "-" ? "\u{2212}" : (marker == "+" ? "+" : " ")
                let body = line.isEmpty ? "" : String(line.dropFirst()).replacingOccurrences(of: "\t", with: "    ")
                var m = TextLayoutEngine.layout(builder(shown, mono, color), fonts: out.context.fonts, left: x + 16, top: top,
                                                width: 14, lineHeight: .fixed(monoLine), wrap: false)
                out.add(m, selectable: false)
                m = TextLayoutEngine.layout(builder(body.isEmpty ? " " : body, mono, color), fonts: out.context.fonts,
                                            left: x + 30, top: top, width: width - 46, lineHeight: .fixed(monoLine), wrap: false)
                out.add(m)
                out.clipGlyphs(rightOf: x + width - 16 - CTFontGetSize(mono) * 0.5)
                bottom = m.bottom
            }
            if last { bottom += 16 }
        default:
            bottom = top
        }
        cardSlice(&out, x: x, y: top, width: width, height: bottom - top, first: first, last: last,
                  fill: Color.codeBackground, border: Color.border, radius: 20)
        out.height = bottom
    }
}

/// A phone row's look, carried in its item's id: `<row id>\u{1F}<style>\u{1F}<symbol>\u{1F}<gap>\u{1F}<flags>`. The
/// id stays the same while the row's words and status change (a tool that ends replaces its item in place).
public struct PhoneChatRowID: Sendable {
    public enum Style: String, Sendable {
        /// The person's message: a trailing bubble.
        case prompt
        /// An image in the transcript (a prompt's attachment).
        case image
        /// The agent's markdown.
        case answer
        /// "Session started …": a centered footnote.
        case session
        /// A thought: the brain row; its words under it while it is live.
        case thought
        /// A tool call: icon, verb, the object in SF Mono, chevron (title `verb\tobject\ttrailing`).
        case tool
        /// A run of tool calls: the summary, its duration, chevron (title `summary\tduration`).
        case group
        /// "Worked for 5s": the fold's line, chevron and hairline (`h` in flags).
        case worked
        /// A quiet one-line row with an icon: stopped, notices, asks (no chevron); `f` in flags: in footnote.
        case line
        /// One edited file's card (title `Edited|Created\tpath\t+N\t−M`, text the snippet's lines).
        case edit
        /// The edited-files card (title `N files changed\t+N\t−M`).
        case files
        /// The answer's action row: copy, share, retry (`r` in flags), more, and the turn's duration (title).
        case actions
        /// A prompt's file: a trailing chip (title `name\tsize`).
        case file
        /// "Working": the thinking dots, the label in body, its elapsed time (title `label\t· 12s`).
        case working
        /// A question waiting for its answer: its card, one page (`PhoneChatPresenter+Question.swift`).
        case question
    }

    public static let separator: Character = "\u{1F}"

    public var rowID: String
    public var style: Style
    public var symbol: String?
    public var gap: CGFloat
    public var flags: String

    public init(rowID: String, style: Style, symbol: String? = nil, gap: CGFloat, flags: String = "") {
        self.rowID = rowID; self.style = style; self.symbol = symbol; self.gap = gap; self.flags = flags
    }

    public var id: String {
        let sep = String(Self.separator)
        return [rowID, style.rawValue, symbol ?? "", String(Int(gap.rounded())), flags].joined(separator: sep)
    }

    /// The look `item` carries, or one from its kind and role (fixtures).
    public init(_ item: TranscriptItem) {
        let parts = item.id.split(separator: Self.separator, omittingEmptySubsequences: false)
        if parts.count >= 4, let style = Style(rawValue: String(parts[1])) {
            rowID = String(parts[0])
            self.style = style
            symbol = parts[2].isEmpty ? nil : String(parts[2])
            gap = CGFloat(Int(parts[3]) ?? 10)
            flags = parts.count > 4 ? String(parts[4]) : ""
            return
        }
        rowID = item.id
        flags = ""
        symbol = nil
        switch (item.kind, item.role) {
        case (.text, .user): style = .prompt; gap = 24
        case (.text, .assistant): style = .answer; gap = 16
        case (.thought, _): style = .thought; gap = 10
        case (.tool, _): style = .tool; gap = 10; symbol = "terminal"
        case (.diff, _): style = .edit; gap = 10
        case (.image, _): style = .image; gap = 10
        }
    }
}
#endif
