import AppKit
import CmuxNextPages

/// A cmux page in a CEF tab (the app's Chromium page host) shows in this view: Chromium draws it in the view's own tree
/// while the tab shows in tree (``CEFTab/presentation``: in-tree pages on, and the page did not fall back to its own
/// window), else in its child window over the view. The page's pane rides a move only in tree (`PageWebView`'s
/// `PaneContentOwnWindow`).
extension CEFTabContentView: PageChromiumDrawingPlace {
    var drawsPageInOwnWindow: Bool { tab?.presentation != .inTree }
}
