public import AppKit

/// Whether a page shows on screen now, the sight half of a web swap (`WebSwapGate.sight(inSight:)`):
/// in a window that is visible and not fully covered (`occlusionState`, which also reads a minimized
/// window, another Space and a hidden app as out of sight), with no hidden view above it and some of
/// it inside its window.
public struct WebSwapSight {
    public init() {}
    public static func inSight(_ view: NSView) -> Bool {
        guard let window = view.window, window.isVisible, window.occlusionState.contains(.visible),
              !view.isHiddenOrHasHiddenAncestor else { return false }
        let shown = view.convert(view.bounds, to: nil).intersection(window.contentView?.frame ?? .zero)
        return !shown.isNull && shown.width > 1 && shown.height > 1
    }
}
