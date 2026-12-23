import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// Words as they came, in a card of their own that wraps them and scrolls once it is 240 tall: the prompt as an agent got it
/// (``detailsLine(_:item:col:context:)``), what a server call was asked and a script (``partLine(_:item:part:col:context:)``).
struct PlainCard {
    var left: CGFloat, right: CGFloat
    /// From its sides to its words; over them and under them it is 8.
    var pad: CGFloat
    var line: CGFloat
    var ink: MacColor
    /// Spaces to a tab.
    var tab: CGFloat = 8
    /// The room under it.
    var foot: CGFloat
    /// While more lies under its foot all of it fades out there, its ring too.
    var fades = false

    static let most: CGFloat = 240
}

extension MacAgentPanePresenter {
    /// One line of the card, a slice of it.
    func plainLine(_ block: Block, item: TranscriptItem, in frame: PlainCard, context: BlockLayoutContext) -> LaidBlock {
        // The item's first block is its header: the card starts at the first line (the scanner marks it; a layout snapshot
        // rebases every line's `start` to 0).
        let first = block.kind == .toolLine && block.flags.contains(.firstInGroup), last = block.flags.contains(.lastInItem)
        let text = plainText(block, item: item, top: first ? 8 : 0, in: frame, boxed: context.boxed, context: context)
        let bottom = (text.bottom + (last ? 8 : 0)).rounded(.up)
        let slice = card(CGRect(x: frame.left, y: 0, width: frame.right - frame.left, height: bottom), top: first, bottom: last)
        return finish(text, height: bottom + (last ? frame.foot : 0), rects: slice)
    }

    /// A card that scrolls keeps 8 at its right for the scrollbar (scrollers.ts), as an output's does.
    func plainText(_ block: Block, item: TranscriptItem, top: CGFloat, in frame: PlainCard, boxed: Bool, context: BlockLayoutContext) -> TextLayout {
        var builder = DisplayBuilder()
        if block.kind == .toolMore {
            builder.append("\(block.extra) more lines", font: code, color: frame.ink.index)
        } else {
            item.text.withUnsafeBufferPointer { bytes in
                appendSyntax(bytes, Int(block.start)..<min(Int(block.end), bytes.count), language: .plain, ink: context.ink ?? [], plain: frame.ink, into: &builder)
            }
        }
        builder.setTabs(every: frame.tab * Self.lineWidth(" ", code))
        return TextLayoutEngine.layout(builder, fonts: context.fonts, left: frame.left + frame.pad, top: top,
                                       width: frame.right - frame.left - 2 * frame.pad - (boxed ? 8 : 0), lineHeight: .page(frame.line), wrap: true)
    }

    /// Whether the card is taller than it may be, laid out as wide as it is without a scrollbar.
    func plainOverflows(_ item: TranscriptItem, in frame: PlainCard, lines: Int, context: BlockLayoutContext) -> Bool {
        let most = PlainCard.most - 16 + 0.5
        // So many lines are, and more letters than any that fit hold.
        if CGFloat(lines) * frame.line > most || item.text.count > 9_000 { return true }
        var height: CGFloat = 0, from = 0
        for line in item.text.split(separator: 10, omittingEmptySubsequences: false) {
            let block = Block(item: 0, kind: .toolLine, flags: [], start: Int32(from), end: Int32(from + line.count))
            height += plainText(block, item: item, top: 0, in: frame, boxed: false, context: context).bottom
            if height > most { return true }
            from += line.count + 1
        }
        return false
    }

    /// Its paddings go by with its words, which the card's edges cut.
    func plainBox(_ frame: PlainCard) -> ScrollBoxRule {
        var rule = ScrollBoxRule(height: Double(PlainCard.most) - 8)
        (rule.left, rule.right) = (Double(frame.left), Double(frame.right))
        (rule.head, rule.over, rule.foot) = (8, 8, Double(frame.foot))
        if frame.fades { (rule.fadeBottom, rule.fadesAll) = (28, true) }
        rule.card = .init(left: rule.left, right: rule.right, radius: 12, ring: MacColor.cardRing.index)
        rule.bar = ScrollBoxRule.Bar(width: 4, right: 2, ends: 2, least: 4, timing: .page, color: MacColor.outputThumb.index)
        rule.bar?.over = 8
        return rule
    }
}
