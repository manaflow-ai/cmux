import CmuxMetalTranscriptCore
import CoreGraphics
import CoreText
import Foundation

/// A chart's card (DiagramBlock.tsx, conversation.css `.cv-diagram`): a bar in the card's fill, which says what it is and has its
/// buttons, and under it the picture in the middle of a ringed box, never blown up. Until the picture's size is known the box has
/// its least height. A click on the picture is its Expand button's.
extension MacAgentPanePresenter {
    private enum Chart {
        static let bar: CGFloat = 28, before: CGFloat = 10, after: CGFloat = 6, gap: CGFloat = 4, radius: Float = 8
        /// A button: 6 beside its word, or its 14 px icon, and 2 over and under its line.
        static let side: CGFloat = 6, icon: CGFloat = 14, tool: CGFloat = 26.75
        /// How far an icon is under its button's top: it stands on the words' baseline.
        static let drop: CGFloat = 3
        static let least: CGFloat = 120, pad: CGFloat = 12
        /// The picture stands on a line's baseline: under it is the rest of that line.
        static let under: CGFloat = 6.75
        /// Why there is no picture: 8 over and under it, 10 beside it.
        static let words = CGSize(width: 10, height: 8)
        static let expand = "expand"
    }

    /// What stands for a card of its host's until there is a picture of it (`.acpmux-render-card`, `.acpmux-tour`): as round, and with
    /// its title where the card has it.
    private enum Live {
        static let radius: Float = 12, left: CGFloat = 18, top: CGFloat = 4, head: CGFloat = 30
        /// A bare one's words, after the room of a call's icon (`.cv-command__error`).
        static let bare: CGFloat = 24, bareHead: CGFloat = 20
    }

    /// How tall the card is without its source, and where its picture goes, from the card's own corner. `sized`: that is the
    /// picture's shape.
    func chartBox(_ chart: RichChart, _ failure: String, width: CGFloat, context: BlockLayoutContext) -> (height: CGFloat, picture: CGRect, sized: Bool) {
        if let live = chart.live { return (live.height, CGRect(x: 0, y: 0, width: width, height: live.height), true) }
        if chart.showsSource {
            let words = chart.failed ? chartWords(failure, top: 0, left: 0, width: width, context: context).bottom + 2 * Chart.words.height : 0
            return (Chart.bar + words, .zero, true)
        }
        // What the source says is near; the picture's own size is exact.
        let known = context.pictures[chart.src]
        guard let own = known ?? chart.size, own.width > 0, own.height > 0 else { return (Chart.bar + Chart.least, .zero, false) }
        let wide = min(own.width, max(1, width - 2 * Chart.pad)), tall = wide * own.height / own.width
        return (Chart.bar + max(Chart.least, 2 * Chart.pad + tall + Chart.under),
                CGRect(x: (width - wide) / 2, y: Chart.bar + Chart.pad, width: wide, height: tall), known != nil)
    }

    static func words(of block: Block, in item: TranscriptItem) -> String {
        String(decoding: item.text.prefix(Int(block.end)).dropFirst(Int(block.start)), as: UTF8.self)
    }

    private func chartWords(_ words: String, top: CGFloat, left: CGFloat, width: CGFloat, context: BlockLayoutContext) -> TextLayout {
        var builder = DisplayBuilder()
        builder.append(words, font: faces.captions.regular, color: MacColor.failure.index)
        return TextLayoutEngine.layout(builder, fonts: context.fonts, left: left + Chart.words.width, top: top, width: max(20, width - 2 * Chart.words.width),
                                       lineHeight: .page(faces.prose.line))
    }

    /// `failure`: why it has no picture.
    func chart(_ chart: RichChart, _ failure: String, y: CGFloat, left: CGFloat, width: CGFloat, context: BlockLayoutContext) -> LaidBlock {
        let box = chartBox(chart, failure, width: width, context: context), card = CGRect(x: left, y: y, width: width, height: box.height)
        var drawn = DrawnPieces()
        if let live = chart.live {
            guard live.height > 0 else {
                // Its host still asks where it would be.
                drawn.pictures.append(PlacedPicture(src: chart.src, frame: card.insetBy(dx: -RichChart.Live.line, dy: -RichChart.Live.line), radius: 0, outline: TranscriptPalette.clear, sized: true))
                return Self.empty.with(height: card.maxY).with(drawn)
            }
            if !live.isBare { drawn.rects.append(PlacedRect(rect: card, color: MacColor.card.index, radius: Live.radius)) }
            let line = faces.bar.line, start = live.isBare ? Live.bare : Live.left
            let top = live.isBare ? min(live.height, Live.bareHead) : Live.head
            drawn.glyphs += ellipsized(chart.label, font: faces.bar.regular, color: MacColor.muted.index, left: left + start, top: y + (live.isBare ? 0 : Live.top) + (top - line) / 2,
                                       width: max(0, width - start - (live.isBare ? 0 : Live.left)), line: line, context: context).glyphs
            drawn.pictures.append(PlacedPicture(src: chart.src, frame: card.insetBy(dx: -RichChart.Live.line, dy: -RichChart.Live.line), radius: 0, outline: TranscriptPalette.clear, sized: true))
            return Self.empty.with(height: card.maxY).with(drawn)
        }
        drawn.rects.append(PlacedRect(rect: CGRect(x: left, y: y, width: width, height: Chart.bar), color: MacColor.card.index, radius: Chart.radius, corners: 3))
        // The ring shows through the bar's fill. Over the source it has no foot: that is the source's own, one pixel down (it draws over this).
        let ring = CGRect(x: left, y: y, width: width, height: box.height + (chart.showsSource ? 1 : 0))
        drawn.rects.append(PlacedRect(rect: ring, color: TranscriptPalette.clear, radius: Chart.radius, corners: chart.showsSource ? 3 : 15, strokeWidth: 1,
                                      strokeColor: MacColor.editCardEdge.index))
        let start = chartTools(chart, top: y, right: card.maxX - Chart.after, context: context, into: &drawn)
        drawn.glyphs += ellipsized(chart.label, font: faces.bar.regular, color: MacColor.chartInk.index, left: left + Chart.before, top: y + (Chart.bar - faces.bar.line) / 2,
                                   width: max(0, start - left - Chart.before), line: faces.bar.line, context: context).glyphs
        if chart.failed {
            let words = chartWords(failure, top: y + Chart.bar + Chart.words.height, left: left, width: width, context: context)
            return finish(words, height: card.maxY, plain: true).with(drawn)
        }
        if !chart.showsSource {
            drawn.pictures.append(PlacedPicture(src: chart.src, frame: box.picture.offsetBy(dx: left, dy: y), radius: 0, outline: TranscriptPalette.clear,
                                                sized: box.sized))
            if chart.tools.contains(where: { $0.id == Chart.expand }) {
                let area = CGRect(x: left, y: y + Chart.bar, width: width, height: box.height - Chart.bar)
                drawn.controls.append(PlacedControl(rect: area, action: "block:\(chart.place):\(Chart.expand)", label: "", radius: 0))
            }
        }
        return Self.empty.with(height: card.maxY).with(drawn)
    }

    /// The bar's buttons, their end at `right`, and where the first of them starts.
    private func chartTools(_ chart: RichChart, top: CGFloat, right: CGFloat, context: BlockLayoutContext, into drawn: inout DrawnPieces) -> CGFloat {
        let widths = chart.tools.map { ($0.icon == nil ? Self.lineWidth($0.label, faces.bar.regular) : Chart.icon) + 2 * Chart.side }
        let start = right - widths.reduce(0, +) - Chart.gap * CGFloat(max(0, widths.count - 1))
        var x = start
        for (tool, width) in zip(chart.tools, widths) {
            let button = CGRect(x: x, y: top + (Chart.bar - Chart.tool) / 2, width: width, height: Chart.tool)
            x = button.maxX + Chart.gap
            if let icon = tool.icon {
                drawn.icons.append(PlacedIcon(rect: CGRect(x: button.midX - Chart.icon / 2, y: button.minY + Chart.drop, width: Chart.icon, height: Chart.icon),
                                              name: icon, color: MacColor.text.index))
            } else {
                var words = DisplayBuilder()
                words.append(tool.label, font: faces.bar.regular, color: MacColor.text.index)
                drawn.glyphs += TextLayoutEngine.layout(words, fonts: context.fonts, left: button.minX + Chart.side, top: button.minY + 2, width: 1_000,
                                                        lineHeight: .page(faces.bar.line), wrap: false).glyphs
            }
            let press = PlacedControl(rect: button, action: "block:\(chart.place):\(tool.id)", label: tool.label, radius: 4,
                                      hover: MacColor.editCardEdge.index, pressed: MacColor.editCardEdge.index)
            drawn.controls.append(tool.icon == nil ? press : press.named())
        }
        return start
    }
}
