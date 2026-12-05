public import AppKit
public import CmuxNextDesign

// The tab row's backing in a see-through window (``TabRowBacking``): under two-tone or the gooey tabs, the theme's
// surface under the whole row at the least alpha that keeps its labels readable over any desktop, so the windows
// behind no longer show through under the titles and the selected folder or blob is the same card as in an opaque
// window. Leo, 2026-11-23: "proper contrast that is only as contrasty as necessary".
/// A strip's row backing: a gradient layer kept under every other layer of the row (the in-card tone and the goo
/// insert theirs at 0 too), full over the pills and fading out over the foot below them.
@MainActor final class RowBackingState {
    /// The theme's surface under the row, made on first use; its opacity 0 when off.
    private var layer: CAGradientLayer?
    /// What ``layer`` was last drawn from.
    private var drawn: RowBackingKey?
    /// The backing last fitted, and to what: a layout with the same theme and window asks nothing.
    private var fit: (input: TabRowBacking.Input, backing: TabRowBacking)?
    /// The row is backed: the strip shades its own row and draws its divider over the backing; the window's shade leaves it.
    private(set) var backed = false
    /// The tabs' pills' bottom in the strip (flipped), from the last layout: the backing fades out below it.
    var pillBottom: CGFloat?

    /// Backs `strip`'s row, or clears it; a row that starts or stops being backed reports again, so the window's
    /// shade leaves it to the strip (`selectedFolderPath(in:)`) or takes it back. O(1).
    func update(_ strip: TabStripView) {
        let runs = strip.isPaneTabRow && !strip.isHidden && (strip.runsIntoCard || strip.tonedInCard)
        guard update(host: strip.layer, bounds: strip.bounds, tokens: strip.themeScope.tokens, runs: runs) else { return }
        strip.reportedCornerFlush = false
        strip.inCardToneDrawn = nil
    }

    /// The selected tab's own folder in `target`'s coordinates, clipped to the tabs' visible run.
    static func folderPath(of strip: TabStripView, in target: CALayer) -> CGPath? {
        guard strip.isPaneTabRow, let id = strip.model.selectedID, let cell = strip.cells[id], let path = cell.folderPath(),
              let clip = strip.tabsClip.layer else { return nil }
        let visible = TabStripView.map(path, from: cell.layer, to: clip).intersection(CGPath(rect: clip.bounds, transform: nil))
        guard !visible.isEmpty else { return nil }
        return TabStripView.map(visible, from: clip, to: target)
    }

    /// Draws or clears the backing in `host`; true when ``backed`` changed. `runs`: the strip is a shown pane tab row
    /// whose selected tab runs into its card. An unchanged row redraws nothing.
    func update(host: CALayer?, bounds: CGRect, tokens: ThemeTokens, runs: Bool) -> Bool {
        var backing: TabRowBacking?
        if runs, let input = TabRowBacking.currentInput(tokens) {
            if fit?.input != input { fit = (input, TabRowBacking.resolve(input)) }
            backing = fit.flatMap { $0.backing.alpha > 0 ? $0.backing : nil }
        }
        let changed = (backing != nil) != backed
        backed = backing != nil
        guard let backing, let host else {
            if let layer, layer.opacity != 0 { layer.opacity = 0 }
            drawn = nil
            return changed
        }
        let made = layer ?? {
            let made = CAGradientLayer()
            made.actions = ["opacity": NSNull(), "colors": NSNull(), "locations": NSNull(), "position": NSNull(),
                            "bounds": NSNull(), "startPoint": NSNull(), "endPoint": NSNull()]
            layer = made
            return made
        }()
        if host.sublayers?.first !== made { host.insertSublayer(made, at: 0) }
        let surface = tokens.surfaceBackground.withAlpha(1).nsColor
        let key = RowBackingKey(bounds: bounds, pillBottom: pillBottom, alpha: backing.alpha, surface: surface)
        guard key != drawn else { return changed }
        drawn = key
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        made.frame = bounds
        made.opacity = 1
        let full = surface.withAlphaComponent(CGFloat(backing.alpha)).cgColor
        // Full over the pills, fading out over the foot below them (flipped: down is +y), so the selected folder
        // meets the content it opens into with no seam where the strip ends.
        let fade = min(1, max(0, (pillBottom ?? bounds.height) / max(1, bounds.height)))
        made.colors = [full, full, surface.withAlphaComponent(0).cgColor]
        made.locations = [0, NSNumber(value: Double(fade)), 1]
        // The gradient's unit space follows the layer's: y 0 is the top only when its contents are flipped.
        let topIsZero = made.contentsAreFlipped()
        made.startPoint = CGPoint(x: 0.5, y: topIsZero ? 0 : 1)
        made.endPoint = CGPoint(x: 0.5, y: topIsZero ? 1 : 0)
        return changed
    }
}

/// What a strip's row backing was drawn from (``RowBackingState/update(host:bounds:tokens:runs:)``).
struct RowBackingKey: Equatable {
    var bounds: CGRect
    var pillBottom: CGFloat?
    var alpha: Double
    var surface: NSColor
}
