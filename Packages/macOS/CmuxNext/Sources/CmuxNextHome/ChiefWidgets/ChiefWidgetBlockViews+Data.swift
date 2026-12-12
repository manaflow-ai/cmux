#if DEBUG
import AppKit
import CmuxHomeCore
import CmuxNextDesign

/// DEBUG ONLY (Chief Widgets Gallery): the primitives that show data: table, metrics, timeline and
/// a grid of pictures.
extension ChiefWidgetBlockViews {
    func table(_ table: ChiefWidgetTable) -> NSView {
        let grid = NSGridView(numberOfColumns: table.columns.count, rows: 0)
        grid.translatesAutoresizingMaskIntoConstraints = false
        grid.rowSpacing = 5
        grid.columnSpacing = 14
        grid.addRow(with: table.columns.map { cwLabel($0, ink.caption, ink.tertiary) })
        for row in table.rows {
            grid.addRow(with: row.enumerated().map { index, cell in
                cwLabel(cell, table.numeric.contains(index) ? ink.digits : ink.body, index == 0 ? ink.text : ink.secondary)
            })
        }
        for index in 0..<table.columns.count where table.numeric.contains(index) {
            grid.column(at: index).xPlacement = .trailing
        }
        let leading = grid.column(at: 0)
        leading.xPlacement = .leading
        return cwRowStack([grid, cwSpacer()], spacing: 0)
    }

    /// Big numbers in a row: label above, value, the change in green or red, a small trend.
    func metrics(_ metrics: [ChiefWidgetMetric]) -> NSView {
        let tiles: [NSView] = metrics.map { metric in
            var valueRow: [NSView] = [cwLabel(metric.value, ink.metric, ink.text)]
            if let delta = metric.delta {
                valueRow.append(cwLabel(delta, ink.caption, ink.tone(metric.deltaGood ? .success : .danger)))
            }
            var lines: [NSView] = [cwLabel(metric.label, ink.caption, ink.tertiary), cwStack(valueRow, .horizontal, spacing: 5,
                                                                                               alignment: .firstBaseline)]
            if !metric.spark.isEmpty {
                lines.append(CWSpark(metric.spark, color: metric.delta == nil ? ink.secondary
                                         : ink.tone(metric.deltaGood ? .success : .danger)))
            }
            return cwBox(cwColumn(lines, spacing: 3, fill: false), fill: ink.well, radius: ChiefWidgetMetrics.innerRadius,
                         padding: NSEdgeInsets(top: 8, left: 10, bottom: 8, right: 10))
        }
        return cwStack(tiles, .horizontal, spacing: 8, alignment: .top, fill: true)
    }

    /// A vertical line of steps: done quiet, now bold with the accent dot, failed red, next hollow.
    func timeline(_ items: [ChiefWidgetTimelineItem]) -> NSView {
        let rows: [NSView] = items.map { item in
            let color: NSColor = switch item.state {
            case .done: ink.tertiary
            case .now: ink.accent
            case .next: ink.well
            case .failed: ink.tone(.danger)
            }
            let dot = item.state == .next ? CWFill(.clear, radius: 4.5, stroke: ink.tertiary) : CWFill(color, radius: 4.5)
            NSLayoutConstraint.activate([dot.widthAnchor.constraint(equalToConstant: 9), dot.heightAnchor.constraint(equalToConstant: 9)])
            let time = cwLabel(item.time, ink.digits, item.state == .now ? ink.text : ink.tertiary)
            time.widthAnchor.constraint(equalToConstant: 72).isActive = true
            var words: [NSView] = [cwLabel(item.title, item.state == .now ? ink.bodyStrong : ink.body,
                                           item.state == .done ? ink.secondary : ink.text)]
            if let detail = item.detail {
                words.append(cwLabel(detail, ink.detail, item.state == .failed ? ink.tone(.danger) : ink.secondary))
            }
            return cwStack([time, dot, cwColumn(words, spacing: 1, fill: false)], .horizontal, spacing: 10, alignment: .top)
        }
        return cwColumn(rows, spacing: 9)
    }

    /// Pictures in a grid with column headings; a video shows its play mark and length; a pick
    /// draws the accent ring on the picked picture.
    func images(_ grid: ChiefWidgetImageGrid) -> NSView {
        let columns = max(grid.columns, 1)
        let gap: CGFloat = 8
        let inner = ChiefWidgetMetrics.width - ChiefWidgetMetrics.padding * 2
        let side = (inner - gap * CGFloat(columns - 1)) / CGFloat(columns)
        var lines: [NSView] = []
        if !grid.headers.isEmpty {
            lines.append(cwStack(grid.headers.map { cwLabel($0, ink.caption, ink.tertiary) }, .horizontal, spacing: gap, fill: true))
        }
        var index = 0
        while index < grid.items.count {
            let slice = grid.items[index..<min(index + columns, grid.items.count)]
            let tiles: [NSView] = slice.map { item in
                let picked = grid.pick?.picked.contains(item.id) == true
                let picture = CWSketch(item, height: columns == 1 ? side * 0.56 : side * (columns > 2 ? 1 : 0.66))
                picture.ring = picked ? ink.accent : NSColor(white: ink.dark ? 1 : 0, alpha: 0.1)
                var parts: [NSView] = [picture]
                if grid.headers.isEmpty || grid.pick != nil { parts.append(cwLabel(item.caption, ink.caption, picked ? ink.text : ink.secondary)) }
                return cwColumn(parts, spacing: 4, fill: true)
            }
            lines.append(cwStack(tiles, .horizontal, spacing: gap, alignment: .top, fill: true))
            index += columns
        }
        return cwColumn(lines, spacing: 6)
    }
}

/// A fixture picture: a sketch of an app window (sidebar, lines, an accent bar) in a light or dark
/// look, so the gallery needs no image files. A real card carries the picture's URL.
final class CWSketch: NSView {
    private let item: ChiefWidgetImageGrid.Item
    var ring: NSColor = .clear

    init(_ item: ChiefWidgetImageGrid.Item, height: CGFloat) {
        self.item = item
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: height).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        let dark = item.look == .dark
        let radius: CGFloat = 8
        let frame = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        NSGraphicsContext.saveGraphicsState()
        frame.addClip()
        (dark ? NSColor(white: 0.13, alpha: 1) : NSColor(white: 0.98, alpha: 1)).setFill()
        bounds.fill()
        let accent = NSColor(hue: item.hue, saturation: 0.55, brightness: dark ? 0.85 : 0.9, alpha: 1)
        let sidebar = NSRect(x: 0, y: 0, width: bounds.width * 0.26, height: bounds.height)
        (dark ? NSColor(white: 0.18, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
        sidebar.fill()
        let ink = dark ? NSColor(white: 1, alpha: 0.22) : NSColor(white: 0, alpha: 0.12)
        for line in 0..<5 {
            let y = bounds.height - 14 - CGFloat(line) * 10
            guard y > 6 else { break }
            ink.setFill()
            NSBezierPath(roundedRect: NSRect(x: 6, y: y, width: sidebar.width - 12, height: 4), xRadius: 2, yRadius: 2).fill()
            NSBezierPath(roundedRect: NSRect(x: sidebar.maxX + 8, y: y, width: (bounds.width - sidebar.maxX - 16) * (line % 2 == 0 ? 0.9 : 0.6),
                                             height: 4), xRadius: 2, yRadius: 2).fill()
        }
        accent.setFill()
        NSBezierPath(roundedRect: NSRect(x: sidebar.maxX + 8, y: 8, width: (bounds.width - sidebar.maxX) * 0.4, height: 9),
                     xRadius: 3, yRadius: 3).fill()
        if let duration = item.duration { drawPlay(duration) }
        NSGraphicsContext.restoreGraphicsState()
        ring.setStroke()
        frame.lineWidth = ring.alphaComponent > 0.5 ? 2 : 1
        frame.stroke()
    }

    private func drawPlay(_ duration: String) {
        NSColor(white: 0, alpha: 0.35).setFill()
        bounds.fill()
        let size: CGFloat = 34
        let circle = NSRect(x: bounds.midX - size / 2, y: bounds.midY - size / 2, width: size, height: size)
        NSColor(white: 1, alpha: 0.9).setFill()
        NSBezierPath(ovalIn: circle).fill()
        let play = NSBezierPath()
        play.move(to: NSPoint(x: circle.midX - 5, y: circle.midY - 8))
        play.line(to: NSPoint(x: circle.midX - 5, y: circle.midY + 8))
        play.line(to: NSPoint(x: circle.midX + 9, y: circle.midY))
        play.close()
        NSColor(white: 0.1, alpha: 1).setFill()
        play.fill()
        let text = NSAttributedString(string: duration, attributes: [
            .font: Typography.system(.monospacedDigit, size: TypeScale.caption, weight: .semibold), .foregroundColor: NSColor.white,
        ])
        text.draw(at: NSPoint(x: bounds.maxX - text.size().width - 8, y: 6))
    }
}
#endif
