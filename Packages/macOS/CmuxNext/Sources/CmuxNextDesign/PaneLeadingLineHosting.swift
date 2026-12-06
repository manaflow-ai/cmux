public import AppKit

/// A window's root view whose chrome draws a line over a pane's leading edge: the sidebar's border, centered on the
/// sidebar's edge, covers half its width of the pane beside it. A pane's tab row asks for it (``PaneTabRowFieldRow``),
/// so what stands at the row's start shows as far from the line as from what follows it.
@MainActor public protocol PaneLeadingLineHosting: NSView {
    /// How much of the leading edge of `row`, a pane's tab row in the window's coordinates, a line covers.
    func leadingLineCover(of row: CGRect) -> CGFloat
}
