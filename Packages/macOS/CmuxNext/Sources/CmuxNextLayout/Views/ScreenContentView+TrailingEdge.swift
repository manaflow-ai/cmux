import AppKit
import CmuxNextDesign

extension ScreenContentView {
    /// Tells each pane the screen shows whether it touches the screen's trailing edge (`ScreenLayout.trailingEdgePanes`;
    /// a floating pane does not), in every update: a split, a close, a zoom or a pane moved changes it. The pane's view
    /// acts on a change only. O(panes) of a tree walk per layout update, never per frame of a resize or a sidebar slide
    /// (the answer is the tree's, not a frame's).
    func showTrailingEdge() {
        let edge = layout.trailingEdgePanes
        for pane in Set(paneFrames.keys).union(layout.panes) {
            (context.hosts[pane]?.content as? PaneContentChrome)?.setPaneTouchesWindowTrailingEdge(edge.contains(pane))
        }
    }
}
