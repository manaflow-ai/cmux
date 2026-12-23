import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// A fenced code card (CodeBlock.tsx, HighlightedCode.tsx, StreamingCode.tsx; conversation.css `.cv-codeblock`): one card
/// per fence, radius 12, the card fill and a 1 px ring, 12/20 Menlo.
///
/// - A fence with a tag has a 45.5 px header: the brackets icon, the tag's name, then Wrap lines and Copy. One without
///   (or `text`) has none: its body starts 13 down, and the buttons lie over its first line's end while the pointer is
///   on the card (`.cv-codeblock--corner`).
/// - A diagram (box-drawing characters and no tag) sets its lines at 1.15 of the font, so each │ meets the next one,
///   and never wraps. It and a fence too long to highlight (`.cv-code-plain`) have Copy alone and one colour.
/// - Lines longer than the card scroll sideways together, cut at the card's ring, with one thumb under the last.
extension MacAgentPanePresenter {
    struct CodeCard {
        let language: CodeLanguage, tag: String
        let diagram: Bool
        /// Drawn by `PlainCodeLines`: a diagram, or past what the page highlights (`highlightedCodeModel.ts`).
        let plain: Bool
        /// Whether it has a header, its words, and whether it has Wrap lines and Open preview.
        let headed: Bool, label: String, wraps: Bool, opens: Bool
        /// The source under a chart's bar.
        let hangs: Bool

        init(_ block: Block, _ fence: CodeFence?) {
            language = CodeLanguage(rawValue: block.meta) ?? .plain
            tag = fence?.tag ?? MacAgentPanePresenter.languageName(language)
            diagram = block.flags.contains(.diagram)
            hangs = fence?.rich?.hangs == true
            plain = diagram || fence?.rich?.plain == true || fence.map { $0.lines > 2_000 || $0.bytes > 200_000 } == true
            if let rich = fence?.rich {
                headed = rich.label != nil
                label = rich.label ?? ""
                wraps = rich.wraps != nil && !plain
                opens = rich.panel
            } else {
                headed = language != .plain
                label = MacAgentPanePresenter.languageLabel(tag)
                wraps = !plain
                opens = false
            }
        }

        var header: CGFloat { headed ? 45.5 : 13 }
        var lineHeight: CGFloat { diagram ? 13.8 : 20 }
        /// Its lines' room inside their box: a character on each side (Pierre), 8 and 12 (`.cv-code-plain`). Measured at
        /// 2x: the pane's highlighted code starts 20.5 in from the card, so 7.5 into the box.
        var lead: CGFloat { plain ? 8 : 7.5 }
        var trail: CGFloat { plain ? 12 : 7.22 }
        var tab: Int { plain ? 8 : 2 }
        /// The corner buttons over an untagged card's first line: how many, what they cover of its box, and the room the
        /// line keeps for them after its end (`--cv-code-corner-clear`, `--cv-code-corner-reserve`).
        var buttons: CGFloat { 1 + (wraps ? 1 : 0) + (opens ? 1 : 0) }
        var veil: CGFloat { headed ? 0 : buttons * 26 + 5 }
        var reserve: CGFloat { headed ? 0 : buttons * 30 + 5 }
    }

    /// `after`: the room under the card (nil: a card's own in a reply read here).
    func codeLine(_ block: Block, item: TranscriptItem, top: CGFloat, col: Column, context: BlockLayoutContext, after: CGFloat? = nil) -> LaidBlock {
        let first = block.flags.contains(.firstInGroup), last = block.flags.contains(.lastInGroup)
        let shape = CodeCard(block, context.fence)
        let wraps = shape.wraps && MacAgentPaneMarks.wraps(item, card: Int(block.extra))
        var builder = DisplayBuilder()
        item.text.withUnsafeBufferPointer { bytes in
            let range = Int(block.start)..<min(Int(block.end), bytes.count)
            appendSyntax(bytes, range, language: shape.plain || !Self.highlighted.contains(shape.tag) ? .plain : shape.language,
                         ink: shape.plain ? nil : context.ink, italics: true, into: &builder)
        }
        builder.setTabs(every: CGFloat(shape.tab) * codeAdvance)
        let body = CGRect(x: col.left + 13, y: top + (first ? shape.header : 0), width: col.right - col.left - 14, height: 0)
        var text = TextLayoutEngine.layout(builder, fonts: context.fonts, left: body.minX + shape.lead, top: body.minY,
                                           width: col.right - col.left - 34 - (first ? shape.reserve : 0),
                                           lineHeight: .page(shape.lineHeight), wrap: wraps)
        var box: SidewaysBox?
        if !wraps {
            box = SidewaysBox(rect: CGRect(x: body.minX, y: body.minY, width: body.width,
                                           height: text.bottom - body.minY + (last ? SidewaysBox.Thumb.code.lane : 0)),
                              content: shape.lead + text.maxLineWidth + shape.trail + (first ? shape.reserve : 0),
                              key: block.extra, edges: .cut, thumb: last ? .code : nil, shared: 0..<text.glyphs.count,
                              veil: first ? shape.veil : 0)
        }
        let cardBottom = text.bottom + (last ? 13 : 0)
        let height = cardBottom + (last ? after ?? 19 + (block.flags.contains(.lastInItem) ? 0 : 12) : 0)
        let rects = card(CGRect(x: col.left, y: top, width: col.right - col.left, height: cardBottom - top),
                         top: first, bottom: last, hangs: shape.hangs)
        var icons: [PlacedIcon] = [], controls: [PlacedControl] = []
        if first {
            if shape.headed {
                var name = DisplayBuilder()
                name.append(shape.label, font: label, color: MacColor.codeText.index)
                text.glyphs += TextLayoutEngine.layout(name, fonts: context.fonts, left: col.left + 47, top: top + 12.75,
                                                       width: 300, lineHeight: .page(20), wrap: false).glyphs
                icons.append(PlacedIcon(rect: CGRect(x: col.left + 21, y: top + 14.75, width: 16, height: 16),
                                        name: MacAgentPaneMarks.icon("code"), color: MacColor.codeText.index))
            }
            // `cornerAction()`: a 26 px button around each 16 px glyph, radius 9, the pane's hover and pressed fills. A
            // header's Copy ends 18 in from the card; a corner's 6, centred on the first line.
            let copy = shape.headed ? CGRect(x: col.right - 44, y: top + 9.75, width: 26, height: 26)
                : CGRect(x: col.right - 32, y: top + shape.lineHeight / 2, width: 26, height: 26)
            func button(_ rect: CGRect, icon: String, color: MacColor, action: String, name: String, block place: String? = nil) {
                icons.append(PlacedIcon(rect: rect.insetBy(dx: 5, dy: 5), name: MacAgentPaneMarks.icon(icon), color: color.index,
                                        revealsOnHover: !shape.headed))
                controls.append(PlacedControl(rect: rect, action: place.map { "block:\($0):\(action)" } ?? "\(action):\(block.extra)", label: name, radius: 9,
                                              hover: MacColor.controlHover.index, pressed: MacColor.controlPressed.index).named())
            }
            // The fence's opening offset in its message (`extra`; a snapshot rebases `start` to the block).
            button(copy, icon: "action.copy", color: .codeActions, action: "copy-code", name: "Copy")
            // Wrap lines on is the glyph at full ink (`aria-pressed`), never a fill.
            if shape.wraps {
                button(copy.offsetBy(dx: -26, dy: 0), icon: "text.wrap",
                       color: wraps ? .text : .codeActions, action: "wrap", name: "Wrap lines")
            }
            if shape.opens, let place = context.fence?.rich?.place {
                button(copy.offsetBy(dx: shape.wraps ? -52 : -26, dy: 0), icon: "view.expand", color: .codeActions, action: "panel", name: "Open preview", block: place)
            }
        }
        return finish(text, height: height, rects: rects, icons: icons, controls: controls, sideways: box)
    }

    func estimateCode(_ block: Block) -> Double {
        let shape = CodeCard(block, nil)
        return shape.lineHeight + (block.flags.contains(.firstInGroup) ? shape.header : 0)
            + (block.flags.contains(.lastInGroup) ? 32 : 0)
    }

    /// How wide one line of a sideways box runs, with its room on both sides.
    public func lineWidth(_ block: Block, bytes: UnsafeBufferPointer<UInt8>) -> CGFloat {
        switch block.kind {
        case .codeLine:
            let shape = CodeCard(block, nil)
            return shape.lead + codeWidth(bytes, tab: shape.tab) + shape.trail
                + (block.flags.contains(.firstInGroup) ? shape.reserve : 0)
        case .toolLine:
            return codeWidth(bytes, tab: 8)
        case .diffLine:
            // The patch's own lines (its file's, a hunk's) stay put; a `+`, `-` or space is not drawn.
            guard !bytes.isEmpty, block.patch?.kind == .code else { return 0 }
            return 2 * codeAdvance + codeWidth(UnsafeBufferPointer(rebasing: bytes[1...]), tab: 2)
        default:
            return 0
        }
    }

    /// A line of code's width: its characters in Menlo's one advance, or as CoreText sets it when it has others.
    func codeWidth(_ bytes: UnsafeBufferPointer<UInt8>, tab: Int) -> CGFloat {
        var columns = 0
        for byte in bytes {
            if byte == 9 { columns += tab - columns % tab } else if byte >= 32, byte < 127 { columns += 1 } else {
                var builder = DisplayBuilder()
                builder.append(bytes: bytes, 0..<bytes.count, font: code, color: MacColor.codeText.index)
                builder.setTabs(every: CGFloat(tab) * codeAdvance)
                return CGFloat(CTLineGetTypographicBounds(CTLineCreateWithAttributedString(builder.string), nil, nil, nil))
            }
        }
        return CGFloat(columns) * codeAdvance
    }

    /// One character of the code face.
    var codeAdvance: CGFloat { Self.hanging(code) / 2 }

    /// The tags the page highlights (webviews `pierre-shiki`), spelled as it takes them: any other draws in one colour.
    private static let highlighted: Set<String> = [
        "typescript", "ts", "mts", "cts", "tsx", "javascript", "js", "mjs", "cjs", "jsx", "json", "jsonc", "markdown", "md",
        "css", "scss", "html", "shellscript", "bash", "sh", "shell", "zsh", "python", "py", "rust", "go", "swift", "yaml", "yml",
        "toml", "sql", "diff", "c", "java", "kotlin", "zig", "lua", "make", "makefile", "dockerfile",
    ]

    /// The fence tag a language came from when the opening line is out of reach (codeBlockModel.ts spells it).
    static func languageName(_ language: CodeLanguage) -> String {
        switch language {
        case .plain, .other: return ""
        case .rust: return "rust"
        case .swift: return "swift"
        case .typescript: return "typescript"
        case .python: return "python"
        case .shell: return "sh"
        case .json: return "json"
        case .go: return "go"
        case .c: return "c"
        case .diff: return "diff"
        }
    }

    /// The header label for a fence tag (codeBlockModel.ts `languageLabel`): a known tag's name, else the tag as typed.
    static func languageLabel(_ tag: String) -> String {
        switch tag {
        case "text", "txt": return "Plain text"
        case "python", "py": return "Python"
        case "json": return "JSON"
        case "diff": return "Diff"
        case "ts", "typescript": return "TypeScript"
        case "js", "javascript": return "JavaScript"
        case "swift": return "Swift"
        case "sh", "bash": return "Shell"
        case "html", "htm": return "HTML"
        case "svg": return "SVG"
        case "markdown", "md": return "Markdown"
        default: return tag
        }
    }
}
