import AppKit
import CmuxNextDesign

/// The narrowest strip at which its first ``tabCount`` unpinned tabs keep their full width, titles whole: the pane's
/// toolbar folds its buttons into the chat's "..." before it takes the tabs below this, so no icon shows beside a cut
/// title (Leo 2026-12-14, tabs cut to "Kun" and "Bisc" beside a full row of icons: "what if we had the terminal/browser
/// icon, maybe even session info, gradually shrink into the ellipsis at narrower widths?"). It reads the model's tabs
/// and the metrics, never a layout (a strip not yet laid out has none), so the toolbar it caps cannot move it.
@MainActor
enum TabRowReadableFloor {
    /// The tabs it keeps whole; more share the strip as before (they shrink, then scroll).
    static let tabCount = 3

    static func width(of strip: TabStripView) -> CGFloat {
        let scale = strip.window?.backingScaleFactor ?? 2, metrics = strip.metrics
        let edges = PaneEdgeLineCover.stripEdges(for: strip, isPaneTabRow: strip.isPaneTabRow, endGap: metrics.endGap(scale: scale),
                                                 scale: scale)
        let unpinned = strip.model.tabs.filter { !$0.isPinned }.count, pinned = strip.model.tabs.count - unpinned
        let tabs = CGFloat(pinned) * metrics.pinnedTabWidth + CGFloat(min(unpinned, tabCount)) * metrics.maxTabWidth
        return edges.leading + edges.trailing + strip.titlebarTrailingRoom + strip.windowControlsInset + tabs
            + (strip.model.showsNewTabButton ? strip.newTabLeadingGap + strip.newTabControlsWidth : 0)
    }
}
