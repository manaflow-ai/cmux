public import AppKit
public import CmuxNextDesign

// The tab row's backing in a see-through window (``TabRowBacking``): under two-tone or the gooey tabs, the theme's
// surface under the whole row at the least alpha that keeps its labels readable over any desktop, so the windows
// behind no longer show through under the titles and the selected folder or blob is the same card as in an opaque
// window. Leo, 2026-11-23: "proper contrast that is only as contrasty as necessary".
extension TabStripView {
    /// Backs the row, or clears it, and keeps the backing under every other layer of the row (the in-card tone and
    /// the goo insert theirs at 0 too). O(1); an unchanged row redraws nothing.
    func updateRowBacking() {
        var backing: TabRowBacking?
        if isPaneTabRow, !isHidden, let input = TabRowBacking.currentInput(themeScope.tokens) {
            if rowBackingFit?.input != input { rowBackingFit = (input, TabRowBacking.resolve(input)) }
            backing = rowBackingFit.flatMap { $0.backing.alpha > 0 ? $0.backing : nil }
        }
        let backed = backing != nil && (runsIntoCard || tonedInCard)
        if backed != rowBacked {
            rowBacked = backed
            // The window's shade leaves a backed row to the strip (``selectedFolderPath(in:)``): redraw it.
            reportedCornerFlush = false
            inCardToneDrawn = nil
        }
        guard backed, let backing, let host = layer else {
            if rowBackingLayer?.opacity != 0 { rowBackingLayer?.opacity = 0 }
            rowBackingDrawn = nil
            return
        }
        let layer: CAGradientLayer
        if let made = rowBackingLayer {
            layer = made
        } else {
            layer = CAGradientLayer()
            layer.actions = ["opacity": NSNull(), "colors": NSNull(), "locations": NSNull(), "position": NSNull(),
                             "bounds": NSNull(), "startPoint": NSNull(), "endPoint": NSNull()]
            rowBackingLayer = layer
        }
        if host.sublayers?.first !== layer { host.insertSublayer(layer, at: 0) }
        let surface = themeScope.tokens.surfaceBackground.withAlpha(1).nsColor
        let key = RowBackingKey(bounds: bounds, pillBottom: rowPillBottom, alpha: backing.alpha, surface: surface)
        guard key != rowBackingDrawn else { return }
        rowBackingDrawn = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        layer.frame = bounds
        layer.opacity = 1
        let full = surface.withAlphaComponent(CGFloat(backing.alpha)).cgColor
        let clear = surface.withAlphaComponent(0).cgColor
        // Full over the pills, fading out over the foot below them (flipped: down is +y), so the selected folder
        // meets the content it opens into with no seam where the strip ends.
        let height = max(1, bounds.height)
        let fade = min(1, max(0, (rowPillBottom ?? bounds.height) / height))
        layer.colors = [full, full, clear]
        layer.locations = [0, NSNumber(value: Double(fade)), 1]
        // The gradient's unit space follows the layer's: y 0 is the top only when its contents are flipped.
        let topIsZero = layer.contentsAreFlipped()
        layer.startPoint = CGPoint(x: 0.5, y: topIsZero ? 0 : 1)
        layer.endPoint = CGPoint(x: 0.5, y: topIsZero ? 1 : 0)
    }
}

/// What a strip's row backing was drawn from (``TabStripView/updateRowBacking()``).
struct RowBackingKey: Equatable {
    var bounds: CGRect
    var pillBottom: CGFloat?
    var alpha: Double
    var surface: NSColor
}
