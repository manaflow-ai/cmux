import AppKit

/// How long a launch image may stay once the page it stands in for has painted. It is not the
/// bound on a page that never reports a first frame: such a page keeps its frame past this
/// (`launchImageMayClear`), because taking it leaves the pane empty. What bounds that case is
/// `AgentPaneLoadingView`'s give-up, which shows the page as it is after two unpainted checks
/// (2 x `paintCheckInterval`, about 8 s). Deferred launch work has its own bound either way:
/// `LaunchImageHold`'s backstop runs the waiters at this limit plus a second.
let paneLaunchImageLimit: Duration = .seconds(3)

extension PaneContentView {
    /// Draws `image` (an agent page's last frame, `AgentPaneLaunchImages`)
    /// under the content, top-left at its point size, until the live page
    /// paints: an agent page is transparent until then, so the pane never
    /// shows empty at launch.
    func showLaunchImage(_ image: NSImage, limit: Duration = paneLaunchImageLimit) {
        clearLaunchImage()
        let view = LaunchImageView(frame: contentHost.bounds)
        view.wantsLayer = true
        view.autoresizingMask = [.width, .height]
        view.layer?.contentsGravity = .topLeft
        view.layer?.contentsScale = image.recommendedLayerContentsScale(window?.backingScaleFactor ?? 2)
        view.layer?.contents = image.layerContents(forContentsScale: view.layer?.contentsScale ?? 2)
        contentHost.addSubview(view, positioned: .below, relativeTo: nil)
        launchImageView = view
        launchImageSizes = [contentHost.bounds.size, image.size]
        launchImageInvokesResizeCallback = true
        // Last quit's content draws in the first frame, like a terminal's (held, it waited 1.5 s: startup-every-path).
        launchReveal.release(contentHost)
        LaunchImageHold.shared.began()
        DebugTimings.markLaunch("agent_pane.launch_image_shown")
        launchImageDeadline.schedule(after: limit) { @MainActor [weak self] in
            guard let self else { return }
            // The frame stands in for a page that has not drawn yet, so the limit alone does not take it: dropping it
            // here handed the pane its empty loading state inside the page's own first-paint budget, a chat that draws,
            // goes dark for seconds, then comes back (Leo 2026-10-22). The page drawing over it takes it, or the pane's
            // give-up on a page that never reports (`AgentPaneLoadingView`, about 8 s against the page's ~10 s
            // `CHAT_DRAW_HOLD_MS` after its handshake), so a daemon slow enough to miss it reveals a still-blank page:
            // that narrows Leo's dark gap; closing it means moving one of the two budgets.
            guard launchImageMayClear?() ?? true else { return }
            clearLaunchImage()
        }
    }

    /// Puts `image` over the content, where it stays until it goes: the page under it shows before the window drew it
    /// there (`AgentPaneView.whenPageShowsOverPicture`), and the picture below it showed the page's empty document,
    /// white, meanwhile. It takes no clicks. Only the frame still showing.
    func raiseLaunchImage(ifShowing image: NSView) {
        guard launchImageView === image, image.superview === contentHost, contentHost.subviews.last !== image else { return }
        contentHost.addSubview(image, positioned: .above, relativeTo: nil)
    }

    /// A page's delayed reveal removes only the frame it stood behind. Another tab may have
    /// installed its own frame in this pane while that page was still loading.
    func clearLaunchImage(ifShowing image: NSView) {
        guard launchImageView === image else { return }
        clearLaunchImage()
    }

    /// Removes the launch image (the page painted, or the pane shows another tab).
    func clearLaunchImage(invokeCallback: Bool = true) {
        launchImageDeadline.cancel()
        // The next frame says for itself whether its limit may take it; `showLaunchImage` clears
        // first, so a frame held over a painted page never inherits a relaunch's answer.
        launchImageMayClear = nil
        if launchImageView != nil { DebugTimings.markLaunch("agent_pane.launch_image_cleared") }
        if let launchImageView {
            launchImageView.removeFromSuperview()
            self.launchImageView = nil
            launchImageSizes = []
            LaunchImageHold.shared.ended()
        }
        // A page that has not painted when the image goes (its limit) shows its loading state.
        guard invokeCallback else {
            onLaunchImageCleared = nil
            return
        }
        let cleared = onLaunchImageCleared
        onLaunchImageCleared = nil
        cleared?()
    }
}

/// A launch image (``PaneContentView/showLaunchImage(_:limit:)``): a picture, so clicks reach the pane under it, as they
/// do when it lies below.
private final class LaunchImageView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
