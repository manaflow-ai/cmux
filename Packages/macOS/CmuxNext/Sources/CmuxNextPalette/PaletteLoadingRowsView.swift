import AppKit
import CmuxNextDesign

/// Static rows for the short interval before a palette page's providers or ranker answer.
/// The bars use the same row height and leading columns as `PaletteRowCell`; they are a quiet
/// layout placeholder, not a second result list and never animate.
final class PaletteLoadingRowsView: NSView {
    let rowCount = Int(PaletteLayout.visibleRows)

    nonisolated override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(false)
        autoresizingMask = [.width, .height]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layout() {
        super.layout()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        performWithTheme {
            let fill = Palette.textTertiary.withAlphaComponent(0.24)
            let rowInset = PaletteLayout.listInset + Metrics.space4
            let iconBox = PaletteLayout.iconBox
            let titleX = rowInset + iconBox + Metrics.space4
            let titleWidths: [CGFloat] = [0.58, 0.42, 0.66, 0.5, 0.72, 0.46, 0.62, 0.54, 0.68, 0.44]
            for index in 0..<rowCount {
                let y = PaletteLayout.listInset + CGFloat(index) * PaletteLayout.rowHeight
                let icon = NSRect(x: rowInset, y: y + (PaletteLayout.rowHeight - iconBox) / 2,
                                  width: iconBox, height: iconBox)
                fill.setFill()
                NSBezierPath(roundedRect: icon, xRadius: PaletteLayout.rowCornerRadius,
                             yRadius: PaletteLayout.rowCornerRadius).fill()

                let width = max(Metrics.space6, (bounds.width - titleX - rowInset) * titleWidths[index % titleWidths.count])
                let title = NSRect(x: titleX, y: y + (PaletteLayout.rowHeight - Metrics.space2) / 2,
                                   width: width, height: Metrics.space2)
                NSBezierPath(roundedRect: title, xRadius: Metrics.space1, yRadius: Metrics.space1).fill()
            }
        }
    }
}
