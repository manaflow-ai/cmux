public import CoreGraphics

/// A pane's hosted view whose content area (the terminal surface or the web
/// page) sits below a header (the tab strip, a browser toolbar). The layout
/// draws the pane border, focus ring and rounded corners around the content
/// area only (user, nxdog9: "our rounded border needs to be drawn only
/// around the browser/terminal area, not around the omnibar as well"), and
/// the view rounds its own content area, so a Chromium page (a child window
/// the layout's clip cannot reach) finds the rounded ancestor it masks to.
@MainActor
public protocol PaneContentChrome: AnyObject {
    /// Whether the content has a decorative rounded pane edge and focus frame. Chats share the
    /// window's glass: framing them also puts a native outline above their page-drawn menus.
    /// Notification attention marks and inactive dim remain separate from this decoration.
    var paneFramesContent: Bool { get }
    /// Points from the view's top edge to its content area.
    var paneHeaderHeight: CGFloat { get }
    /// Points from the content area to the view's bottom edge (a tab bar at
    /// the bottom, `tabs.barPosition`); 0 without one.
    var paneFooterHeight: CGFloat { get }
    /// Called whenever `paneHeaderHeight` changes (a toolbar hides, the tab
    /// strip height token changes, another tab's content is shown).
    var onPaneHeaderHeightChange: (() -> Void)? { get set }
    /// Rounds the content area's corners with `radius` (0 is square).
    func setPaneContentCornerRadius(_ radius: CGFloat)
    /// The pane moved or resized in its window (layout step, sidebar show
    /// or hide, column scroll), so window-relative chrome can re-check
    /// itself (a tab strip under the traffic lights).
    func paneFrameInWindowDidChange()
    /// How strongly the view's own chrome (its tab strip) draws: full in
    /// the focused pane, subtle in the others (`appearance.focusIndicator`).
    func setChromeEmphasis(_ emphasis: ChromeEmphasis, animated: Bool)
    /// Whether the layout that the pane's screen shows has this pane zoomed. The layout says it in the pass that
    /// shows a zoom or an unzoom, when it placed the panes, so the view's own zoom marks (an Exit Zoom control)
    /// change with the frame that shows the zoom or the unzoom, not with the key before it.
    func setPaneShownZoomed(_ zoomed: Bool)
    /// Whether the pane touches its screen's trailing edge, from the split tree (`ScreenLayout.trailingEdgePanes`): only
    /// that pane's top-row tab strip keeps the window a drag room past + (#73016). Told in every layout update.
    func setPaneTouchesWindowTrailingEdge(_ touches: Bool)
}

extension PaneContentChrome {
    public var paneFramesContent: Bool { true }
    public var paneFooterHeight: CGFloat { 0 }
    public func paneFrameInWindowDidChange() {}
    public func setChromeEmphasis(_ emphasis: ChromeEmphasis, animated: Bool) {}
    public func setPaneShownZoomed(_ zoomed: Bool) {}
    public func setPaneTouchesWindowTrailingEdge(_ touches: Bool) {}
}
