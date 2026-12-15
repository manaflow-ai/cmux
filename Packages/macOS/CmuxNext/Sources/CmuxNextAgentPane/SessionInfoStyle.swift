import AppKit
import CmuxNextDesign

/// What a section or row needs from the panel: its colors and how a click reaches the page. A value,
/// not the store, so a row holds no reference to it.
struct SessionInfoInk {
    let colors: AgentPaneSessionInfoColors
    let act: (String, CGRect?) -> Void
    let rect: (NSView) -> CGRect?
    let move: (String, NSView, NSPoint) -> Void
    let flush: () -> Void

    init(colors: AgentPaneSessionInfoColors, act: @escaping (String, CGRect?) -> Void, rect: @escaping (NSView) -> CGRect?, move: @escaping (String, NSView, NSPoint) -> Void = { _, _, _ in }, flush: @escaping () -> Void = {}) {
        self.colors = colors
        self.act = act
        self.rect = rect
        self.move = move
        self.flush = flush
    }
}

/// The panel's grid, the web panel's (sessionInfo.css) on the shared layout grid (design/grid.md
/// section 3): a line's highlight sits `edge` in from the panel; inside it every header and row puts
/// its icon in one 16 box at `lead`, starts its title on `text` (lead + box + 8) whether or not it has
/// an icon, and ends its trailing value or control `trail` in from the highlight's right end.
enum SessionInfoMetrics {
    /// The panel's edge to a line's highlight (the web body's side padding).
    static let edge: CGFloat = LayoutGrid.sidebarHighlightInset
    /// The panel's edge to the icon column (`lead`).
    static let inset: CGFloat = edge + LayoutGrid.gap
    /// The icon column's box; every leading mark centers in it, whatever its glyph's size.
    static let iconBox: CGFloat = LayoutGrid.iconBox
    /// Chevrons, spinners and other small marks draw at this size, centered in the icon box.
    static let glyph: CGFloat = LayoutGrid.glyph
    /// A line's highlight to its title column (`text`): lead, the icon box, then one gap.
    static let text: CGFloat = LayoutGrid.gap + iconBox + LayoutGrid.gap
    /// A line's highlight's right end to its trailing column's right edge.
    static let trail: CGFloat = LayoutGrid.gap
    static let rowHeight: CGFloat = LayoutGrid.row
    static var rowRadius: CGFloat { Metrics.insetCornerRadius }
    static let indent: CGFloat = LayoutGrid.sidebarDepthIndent
    static let groupGap: CGFloat = LayoutGrid.gapInner
    static let padding: CGFloat = LayoutGrid.gap
}

/// One line of the panel, as values: a section's title row, a row, or a section's "View all".
