public import CmuxNextDesign

/// A cmux page on the Chromium engine draws in Chromium's child window over its pane, not in this view's layer: its
/// pane does not ride a move (``PaneContentOwnWindow``). On WebKit, or on Chromium with in-tree pages (the page draws
/// in the pane's view tree, ``PageChromiumPage/drawsInOwnWindow``), it draws under the move's clip and rides.
extension PageWebView: PaneContentOwnWindow {
    public var drawsInOwnWindow: Bool { chromiumSession?.page.drawsInOwnWindow == true }
}
