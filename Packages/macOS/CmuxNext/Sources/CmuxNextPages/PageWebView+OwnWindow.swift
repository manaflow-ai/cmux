public import AppKit
public import CmuxNextDesign

/// A cmux page on the Chromium engine draws in Chromium's child window over its pane, not in this view's layer: its
/// pane does not ride a move (``PaneContentOwnWindow``). A layer hosted Chromium page (its pixels in a `CALayerHost` in
/// this window's tree, as a browser pane's page) and an in-tree page (the page draws in the pane's view tree,
/// ``PageChromiumDrawingPlace``) draw under the move's clip, so the pane's moving clip cuts them and the pane rides, as a
/// browser pane does: a chat's Cmd-Shift-Enter zoom moves (Lawrence 2026-11-28, ask-a9b8547676: "animation is missing
/// when i cmd shift enter on a chat thread?"). On WebKit it draws in its layer and rides.
extension PageWebView: PaneContentOwnWindow {
    public var drawsInOwnWindow: Bool {
        guard let page = chromiumSession?.page else { return false }
        if page.drawsInHostLayer { return false }
        return (page.contentView as? any PageChromiumDrawingPlace)?.drawsPageInOwnWindow ?? true
    }
}

/// A Chromium page's view (``PageChromiumPage/contentView``) that says where Chromium draws the page: in a child window
/// over it, or in its own view tree (in-tree pages, which a move's clip cuts as it cuts a WebKit page). A content view
/// that says nothing draws in a child window.
@MainActor
public protocol PageChromiumDrawingPlace: NSView {
    /// Whether Chromium draws the page in a child window over this view now (false: in this view's tree). Read live: an
    /// in-tree page that fell back to its own window answers true from then on.
    var drawsPageInOwnWindow: Bool { get }
}
