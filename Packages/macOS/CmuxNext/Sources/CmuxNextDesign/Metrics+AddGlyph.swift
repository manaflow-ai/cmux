public import AppKit

// The one size class of the window's add buttons: the tab row's New Tab + and its pane-type
// chevron, and the sidebar's New Workspace + (Leo 2026-11-07: "decrease the size of the tab area
// plus button, or increase the size of the new workspace area button? Or I guess, like, probably
// do something in the middle"). The tab row drew a 10 pt + at 1.4 pt and the sidebar its pack icon,
// an 8 pt + at 0.9 pt; both now draw the one + between them, and the chevron beside a + matches it.
extension Metrics {
    /// How far the + reaches end to end: 9 pt at Compact, between the two it replaces.
    public static var addGlyphExtent: CGFloat { addGlyph.extent }
    /// The add controls' stroke in every interaction state.
    public static var addGlyphLineWidth: CGFloat { addGlyph.lineWidth }
    /// The tab row's pane-type chevron beside its +: an SF chevron at this point size spans about
    /// the +'s width. (The sidebar's chooser keeps its smaller menu-indicator chevron.)
    public static var addMenuChevronPointSize: CGFloat { addGlyph.chevronPointSize }

    /// The three, from `tokens.metrics_add_glyph` (three quarters of the small icon on the half-point grid).
    private static var addGlyph: AddGlyphRule.Reply {
        Metrics.memo.rules.answer(AddGlyphRule(smallIconSize: smallIconSize, space1: space1))
    }
}

extension CGPath {
    /// The add buttons' +, centered on `center` and snapped to the device pixels of `scale`. Draw it through
    /// ``PlusButtonLook`` (a + button) or ``PlusButtonLook/drawGlyph(in:center:ink:)``, never on its own: the
    /// `plus-button` guardrail refuses any other +.
    public static func addGlyph(center: CGPoint, scale: CGFloat) -> CGPath {
        // `tokens.metrics_add_glyph_path`: the horizontal then the vertical stroke, the center on the pixel grid.
        let strokes = Metrics.memo.rules.answer(AddGlyphPathRule(center: RulePoint(center), scale: scale,
                                                           smallIconSize: Metrics.smallIconSize))
        let path = CGMutablePath()
        for stroke in strokes {
            path.move(to: stroke[0].point)
            path.addLine(to: stroke[1].point)
        }
        return path
    }
}
