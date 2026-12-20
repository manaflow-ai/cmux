public import AppKit

/// The pane's saved-frame cover while an adopted page draws in its new place.
@MainActor
public protocol AgentPaneMoveCoverHost: NSView {
    var launchImageView: NSView? { get }
    var launchImageInvokesResizeCallback: Bool { get set }
    var onLaunchImageCleared: (() -> Void)? { get set }
    /// Draws `image` under the content until the live page paints. `place` is where its pixels go in the content
    /// area (``AgentPagePicture/page``: points, origin top-left, y down); nil draws it top-left over the whole area.
    func showLaunchImage(_ image: NSImage, at place: CGRect?, limit: Duration)
    func clearLaunchImage(ifShowing image: NSView)
}

extension AgentPaneMoveCoverHost {
    /// A picture of the whole content area.
    public func showLaunchImage(_ image: NSImage, limit: Duration) { showLaunchImage(image, at: nil, limit: limit) }
}

extension AgentPaneView {
    /// A parked spare's exact-size frame covers its move until the live page draws at its resting size.
    /// `keepsDrawnFrame`: the page moves between two panes that show the same tab, the stand-in's and the one that took
    /// it over (a create the daemon answered); a Chromium page that owes the frame of its new screen then shows what it
    /// drew until it draws that, rather than leave the new pane to its bare ground (one held out of sight for a paint
    /// hold still waits outside the window, where it draws, and shows with what it drew at its pane's size when the
    /// hold ends first).
    public func coverMove(in host: any AgentPaneMoveCoverHost, size: CGSize, limit: Duration, keepsDrawnFrame: Bool = false, mark: @escaping (String) -> Void) {
        let appearance = host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        let own = redraw.takeRememberedFrame(size: size, appearance: appearance)
        let image = size == .zero || host.launchImageView != nil ? nil : own ?? AgentPaneNewTabFrame.shared.image(size: size, appearance: appearance, screen: model.newTab)
        mark(image == nil ? "newTab.cover.none \(size) \(String(describing: appearance))" : own != nil ? "newTab.cover.own" : "newTab.cover")
        if let image {
            host.showLaunchImage(image, limit: limit)
            host.launchImageInvokesResizeCallback = false
            host.onLaunchImageCleared = { [weak self] in self?.revealMovedPage() }
        }
        let imageView = image == nil ? nil : host.launchImageView
        let clear = { [weak host, weak imageView] in
            mark("newTab.cover.cleared")
            if let imageView { host?.clearLaunchImage(ifShowing: imageView) }
        }
        // The page took another screen's context and has not drawn it: the frame it keeps is the screen before.
        let owed = owesNewTabFrame
        if owed { mark("newTab.cover.owed") }
        if pageDrawsOverCovers {
            // Such a page draws over any cover, in its own window: it stays out of the pane until its frame.
            placeMovedChromiumPage(requiringFrame: owed && !(keepsDrawnFrame && !drawsUnseenForHold), keepsDrawnFrame: keepsDrawnFrame)
            _ = whenMovedPageShows(clear)
        } else {
            hideMovedPage(overPicture: image != nil, until: clear)
        }
    }
}
