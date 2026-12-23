import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText

/// What stands at the right end of a call's line (conversation.css `.cv-command__meta`).
struct CallEnd {
    /// What it takes of its line, with the room between the words and it.
    var room: CGFloat = 0
    var glyphs: [PlacedGlyph] = [], rects: [PlacedRect] = [], icons: [PlacedIcon] = [], tips: [PlacedTip] = []
    /// Where the address of the page it serves is, if any, and the line under that while the pointer is on it.
    var page: (rect: CGRect, under: PlacedRect)?
}

extension MacAgentPanePresenter {
    /// The page a call serves (PreviewChip.tsx), the dot of a result not seen yet (ReactionMark.tsx), that the reader approved it
    /// (ApprovedMark.tsx), and how long it has run, or how long a thought took: 8 apart, the last one's end at `right`, in a row whose
    /// top is `top`. A time has room for the widest of its shape, so that no tick moves anything.
    func callEnd(_ page: MacAgentPanePageRow, right: CGFloat, top: CGFloat, context: BlockLayoutContext) -> CallEnd {
        let small = Self.tabular(12, bold: false), marks = page.marks
        var end = CallEnd(), x = right, isLast = true
        /// The left of the next one to the left, `width` wide.
        func place(_ width: CGFloat) -> CGFloat {
            x -= width + (isLast ? 0 : 8)
            isLast = false
            return x
        }
        func put(_ words: String, _ font: CTFont, _ color: MacColor, at left: CGFloat) -> TextLayout {
            var builder = DisplayBuilder()
            builder.append(words, font: font, color: color.index)
            let laid = TextLayoutEngine.layout(builder, fonts: context.fonts, left: left, top: top + 6, width: 100_000, lineHeight: .page(20), wrap: false)
            end.glyphs += laid.glyphs
            return laid
        }
        if let time = page.time(at: context.now) {
            _ = put(time, small, .muted, at: place(Self.lineWidth(MacAgentPanePageRow.widest(time), small)))
        } else if page.thought, !page.took.isEmpty {
            let figures = Self.tabular(13, bold: false)
            _ = put(page.took, figures, .muted, at: place(Self.lineWidth(page.took, figures)))
        }
        // A call that went on in the background says so to a screen reader only, which takes a place all the same (BackgroundMark.tsx).
        // Its time counts from its start, that of one the turn waits for only after a while.
        if !marks.page.isEmpty || page.clock?.from == 0 { _ = place(0) }
        if !marks.approved.isEmpty { _ = put(marks.approved, small, .muted, at: place(Self.lineWidth(marks.approved, small))) }
        if !marks.fresh.isEmpty {
            // With nothing after it, it is in the middle of a glyph's room; else 6 more part it from that.
            let left = isLast ? place(16) + 5 : place(12), dot = CGRect(x: left, y: top + 13, width: 6, height: 6)
            end.rects.append(PlacedRect(rect: dot, color: MacColor.accent.index, radius: 3))
            end.tips.append(PlacedTip(rect: dot, words: marks.fresh))
        }
        if !marks.page.isEmpty {
            // A globe and the address, 24 figures wide at most with it.
            let words = Self.oneLine(marks.page, font: small, width: 24 * Self.lineWidth("0", small) - 18), width = Self.lineWidth(words, small)
            let left = place(18 + width), color = MacColor.accent.index
            end.icons.append(PlacedIcon(rect: CGRect(x: left, y: top + 9, width: 14, height: 14), name: MacPackIcon("link.web", row: true).atlasName, color: color))
            let baseline = put(words, small, .accent, at: left + 18).lines.first?.origin.y ?? top
            end.page = (CGRect(x: left, y: top + 6, width: 18 + width, height: 20), PlacedRect(rect: CGRect(x: left + 18, y: baseline + 1, width: width, height: 1), color: color))
        }
        if !isLast { end.room = right - x + 8 }
        return end
    }
}
