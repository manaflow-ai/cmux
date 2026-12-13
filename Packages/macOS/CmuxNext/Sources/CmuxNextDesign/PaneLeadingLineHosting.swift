public import AppKit

/// A window's root view whose chrome draws a line over a pane's edge: the sidebar's border, centered on the
/// sidebar's edge, covers half its width of the pane beside it. Pane tab rows ask for it (`PaneTabRowFieldRow`,
/// `TabStripView`), so tabs and fields keep the same visible gap from the border as above and below.
@MainActor public protocol PaneLeadingLineHosting: NSView {
    /// How much of the leading edge of `row`, a pane's tab row in the window's coordinates, a line covers.
    func leadingLineCover(of row: CGRect) -> CGFloat
    /// How much of the trailing edge of `row`, a pane's tab row in the window's coordinates, a line covers.
    func trailingLineCover(of row: CGRect) -> CGFloat
}

public extension PaneLeadingLineHosting {
    func trailingLineCover(of row: CGRect) -> CGFloat { 0 }
}

/// Pixel-snapped leading and trailing chrome-line overlap for a pane strip view.
@MainActor public struct PaneEdgeLineCover {
    public init() {}
    public struct Insets: Equatable, Sendable {
        public var leading: CGFloat = 0, trailing: CGFloat = 0
        public static let zero = Insets()
    }

    public static func insets(for view: NSView, scale: CGFloat) -> Insets {
        guard view.window != nil, !view.bounds.isEmpty,
              let host = sequence(first: view.superview, next: { $0?.superview })
                  .lazy.compactMap({ $0 as? any PaneLeadingLineHosting }).first
        else { return .zero }
        let row = view.convert(view.bounds, to: nil), px = max(scale, 1)
        return Insets(leading: max(0, (host.leadingLineCover(of: row) * px + 0.0001).rounded(.down) / px),
                      trailing: max(0, (host.trailingLineCover(of: row) * px + 0.0001).rounded(.down) / px))
    }

    /// Leading/trailing strip padding including any chrome line covering the strip's edges.
    public static func stripEdges(for strip: NSView, isPaneTabRow: Bool, endGap: CGFloat, scale: CGFloat) -> (leading: CGFloat, trailing: CGFloat, cover: Insets) {
        let followsField = PaneTabRowFieldRow.followsField(strip)
        let shellFlush = isPaneTabRow && CornerFlush.isShellActive && !followsField
        let cover = (isPaneTabRow && !CornerFlush.isShellActive) ? insets(for: strip, scale: scale) : .zero
        return (shellFlush ? 0 : endGap + (followsField ? 0 : cover.leading), endGap + cover.trailing, cover)
    }
}
