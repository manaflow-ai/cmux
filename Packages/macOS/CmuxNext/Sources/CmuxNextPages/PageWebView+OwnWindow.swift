public import CmuxNextDesign

/// A cmux page on the Chromium engine that draws in Chromium's child window over its pane, not in this view's layer:
/// its pane does not ride a move (``PaneContentOwnWindow``). A layer hosted Chromium page (its pixels in a
/// `CALayerHost` in this window's tree, as a browser pane's page) draws in its layer, so the pane's moving clip cuts
/// it and its pane rides, as a browser pane does: a chat's Cmd-Shift-Enter zoom moves (Lawrence 2026-11-28,
/// ask-a9b8547676: "animation is missing when i cmd shift enter on a chat thread?"). On WebKit it draws in its layer
/// and rides.
extension PageWebView: PaneContentOwnWindow {
    public var drawsInOwnWindow: Bool {
        guard let page = chromiumSession?.page else { return false }
        return !page.drawsInHostLayer
    }
}
