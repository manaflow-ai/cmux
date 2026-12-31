import AppKit
import CmuxNextAgentPane
import CmuxNextDesign

/// Post-paint bound once painted (`launchImageMayClear` holds unpainted frames; `AgentPaneLoadingView`/`LaunchImageHold` bound waiters).
let paneLaunchImageLimit: Duration = .seconds(3)

extension PaneContentView {
    /// Draws `image` under the content until the live page paints; a picture under a native row draws at `place`.
    func showLaunchImage(_ image: NSImage, at place: CGRect? = nil, limit: Duration = paneLaunchImageLimit) { showLaunchImage(image, at: place, paneSize: nil, limit: limit) }

    func showLaunchImage(_ image: NSImage, at place: CGRect?, paneSize: CGSize?, limit: Duration = paneLaunchImageLimit) {
        clearLaunchImage(); CATransaction.begin(); CATransaction.setDisableActions(true); endPaintHold()
        let view = PassThroughView(frame: contentHost.bounds) // a picture: clicks reach the pane, over it too
        view.wantsLayer = true; view.autoresizingMask = [.width, .height]
        AgentPagePicture.draw(image, at: place, in: view, scale: window?.backingScaleFactor ?? 2)
        contentHost.addSubview(view, positioned: .below, relativeTo: nil); CATransaction.commit()
        launchImageView = view
        launchImageSizes = AgentPaneLaunchImagePolicy.acceptedSizes(host: contentHost.bounds.size, image: image.size, pane: paneSize)
        launchImageInvokesResizeCallback = true
        launchReveal.release(contentHost) // Last quit's content draws in the first frame, like a terminal's.
        LaunchImageHold.shared.began()
        DebugTimings.markLaunch("agent_pane.launch_image_shown")
        scheduleLaunchImageDeadline(after: limit)
    }

    /// Holds `image` past `paneLaunchImageLimit` while a deferred/restoring pane waits for its live view.
    func holdDeferredLaunchImage(ifShowing image: NSView, limit: Duration = AgentPaneLaunchImagePolicy.deferredLimit) {
        guard launchImageView === image else { return }
        deferredLaunchImage = image; launchImageMayClear = { false }
        launchImageDeadline.schedule(after: limit) { @MainActor [weak self, weak image] in
            if let self, let image { clearLaunchImage(ifShowing: image) }
        }
    }

    /// Replaces any deferred hold on `image` with the live view's post-paint guard and deadline.
    func attachLaunchImageClearGuard(ifShowing image: NSView, limit: Duration = paneLaunchImageLimit, mayClear: @escaping @MainActor () -> Bool) {
        guard launchImageView === image else { return }
        deferredLaunchImage = nil; launchImageMayClear = mayClear
        scheduleLaunchImageDeadline(after: limit)
    }

    private func scheduleLaunchImageDeadline(after limit: Duration) {
        launchImageDeadline.schedule(after: limit) { @MainActor [weak self] in
            // Keep unpainted frames past the limit so a chat never draws, goes dark for seconds, then comes back (Leo 2026-10-22).
            guard let self, launchImageMayClear?() ?? true else { return }
            clearLaunchImage()
        }
    }

    /// Puts `image` (still showing) over the page (`AgentPaneView.whenPageShowsOverPicture`).
    func raiseLaunchImage(ifShowing image: NSView) { if launchImageView === image, image.superview === contentHost { contentHost.addSubview(image, positioned: .above, relativeTo: nil) } }

    /// A rebind can arrive before a painted chat's move frame. Only the launch image awaiting its first view can go.
    func clearDeferredLaunchImage() { if let deferredLaunchImage { clearLaunchImage(ifShowing: deferredLaunchImage) } }

    /// A page's delayed reveal removes only the frame it stood behind.
    func clearLaunchImage(ifShowing image: NSView) { if launchImageView === image { clearLaunchImage() } }

    /// Removes the launch image (the page painted, or the pane shows another tab).
    func clearLaunchImage(invokeCallback: Bool = true) {
        launchImageDeadline.cancel(); launchImageMayClear = nil; deferredLaunchImage = nil
        if launchImageView != nil { DebugTimings.markLaunch("agent_pane.launch_image_cleared") }
        CATransaction.begin(); CATransaction.setDisableActions(true); defer { CATransaction.commit() }
        if let launchImageView { launchImageView.removeFromSuperview(); self.launchImageView = nil; launchImageSizes = []; LaunchImageHold.shared.ended() }
        guard invokeCallback else { onLaunchImageCleared = nil; return }
        let cleared = onLaunchImageCleared; onLaunchImageCleared = nil; cleared?()
    }
}
