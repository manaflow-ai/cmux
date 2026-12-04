public import AppKit

/// The pane's saved-frame cover while an adopted page draws in its new place.
@MainActor
public protocol AgentPaneMoveCoverHost: NSView {
    var launchImageView: NSView? { get }
    var launchImageInvokesResizeCallback: Bool { get set }
    var onLaunchImageCleared: (() -> Void)? { get set }
    func showLaunchImage(_ image: NSImage, limit: Duration)
    func clearLaunchImage(ifShowing image: NSView)
}

extension AgentPaneView {
    /// A parked spare's exact-size frame covers its move until the live page draws at its resting size. A Chromium spare that
    /// painted needs none: it lies out of sight until it drew at its new size (``placeMovedChromiumPage(requiringFrame:moved:)``), and
    /// the pane keeps what it showed until then; a picture there was work in Cmd-T's own turn (2026-12-04: none was ever
    /// found before the pictures took the pane's size, and a warm Cmd-T showed no empty frame).
    public func coverMove(in host: any AgentPaneMoveCoverHost, size: CGSize, limit: Duration, mark: @escaping (String) -> Void) {
        let appearance = host.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]), ready = pageDrawsOverCovers && model.hasPainted
        let own = redraw.takeRememberedFrame(size: size, appearance: appearance)
        let image = size == .zero || host.launchImageView != nil || ready ? nil : own ?? AgentPaneNewTabFrame.shared.image(size: size, appearance: appearance, look: newTabLook(scale: host.window?.backingScaleFactor))
        mark(ready ? "newTab.cover.ready" : image == nil ? "newTab.cover.none \(size) \(String(describing: appearance))" : own != nil ? "newTab.cover.own" : "newTab.cover")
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
        if pageDrawsOverCovers {
            placeMovedChromiumPage()
            _ = whenMovedPageShows(clear)
        } else {
            hideMovedPage(overPicture: image != nil, until: clear)
        }
    }
}
