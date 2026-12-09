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
    public func coverMove(in host: any AgentPaneMoveCoverHost, size: CGSize, limit: Duration, mark: @escaping (String) -> Void) {
        let appearance = host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
        // The theme the page draws in once in `host`, and whether it is another than where it waited (a workspace with
        // colors of its own, a theme changed while it was parked). No picture of another theme covers it, nor does the
        // page show before it drew a frame in the new one: with no picture the pane's ground, in the theme's own
        // colors, stands in (Leo, 2026-12-09: "opening new workspaces it shifts the composer a little bit and flickers
        // and there's the same unthemed flicker").
        let theme = Self.themeKey(in: host, surface: surfaceKind)
        let rethemed = theme != pageThemeKey
        let own = redraw.takeRememberedFrame(size: size, appearance: appearance, theme: theme)
        let image = size == .zero || host.launchImageView != nil ? nil
            : own ?? AgentPaneNewTabFrame.shared.image(size: size, appearance: appearance, screen: model.newTab, theme: theme)
        mark(image == nil ? "newTab.cover.none \(size) \(String(describing: appearance))\(rethemed ? " rethemed" : "")"
            : own != nil ? "newTab.cover.own" : "newTab.cover")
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
            // Such a page draws over any cover, in its own window: it stays out of the pane until a frame there, one
            // drawn in the theme the move pushes it first (rethemed) or the one it owes for the context it took (owed).
            placeMovedChromiumPage(requiringFrame: rethemed || owed)
            _ = whenMovedPageShows(clear)
        } else {
            hideMovedPage(overPicture: image != nil, rethemed: rethemed, until: clear)
        }
    }
}
