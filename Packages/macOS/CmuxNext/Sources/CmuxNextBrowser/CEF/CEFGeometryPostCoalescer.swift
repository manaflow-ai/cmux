import AppKit
import CmuxNextWakeups

/// At most one fork geometry post (`CmuxParentViewGeometryDidChange`) per display frame for a page whose window is
/// detached for a divider drag (``CEFLayerHosting/resizeMotion(active:)``). A drag frame posts a chat page's host
/// 2-3 times (the window's page update, the chat's native rects, the frame-notice stand-in): 32-38 posts in a split
/// drag against 2-4 for a terminal pane, each a fork tracker update that re-reads clip and occlusion and re-places the
/// detached page window (about 0.2 ms each on the main thread). Detached, the page window is not on screen (its
/// pixels show through the hosted layer), so only the frame's last geometry matters: the first post of a frame goes
/// now, later ones in that frame are owed and go once at the next display frame, and an owed post always goes before
/// the page window attaches again (``flush()``), so the landing places the window at the final geometry.
@MainActor
final class CEFGeometryPostCoalescer {
    /// Sends the post (the fork's tracker update).
    private let post: () -> Void
    /// Asks for one display frame tick (``frameDidTick()``): the host view's window's ``FrameScheduler``; a fake in tests.
    private let requestFrames: () -> Void
    /// A post the current frame already sent: later ones in it are owed.
    private var postedThisFrame = false
    /// A post this frame held back; it goes at the next frame or before an attach.
    private(set) var owed = false

    /// Display frames of the view's window; active only while a post is owed or just went.
    private var frames: FrameClient?

    init(post: @escaping () -> Void, requestFrames: @escaping () -> Void) {
        self.post = post
        self.requestFrames = requestFrames
    }

    /// The coalescer of `view`'s posts, ticking on its window's ``FrameScheduler``.
    convenience init(view: CEFHostView) {
        weak var box: CEFGeometryPostCoalescer?
        self.init(post: { [weak view] in view?.sendGeometryPost() }, requestFrames: { box?.activateFrames() })
        box = self
        frames = FrameClient(owner: "cef.geometry-coalesce", isAnimation: false,
                             scheduler: { [weak view] in view.map(FrameScheduler.forView) ?? .app },
                             dropped: { box?.flush() }) { _ in box?.frameDidTick() ?? false }
    }

    private func activateFrames() { frames?.activate() }

    /// A geometry post is wanted. `coalesce`: the page window is detached for a drag; otherwise it goes now (and covers
    /// any owed one).
    func request(coalesce: Bool) {
        guard coalesce else {
            owed = false
            // Attached: no frame window is open, so the next detached drag's first post goes at once.
            postedThisFrame = false
            post()
            return
        }
        guard postedThisFrame else {
            postedThisFrame = true
            post()
            requestFrames()
            return
        }
        owed = true
    }

    /// A display frame: an owed post goes now and counts as this frame's. Returns whether to tick again.
    func frameDidTick() -> Bool {
        guard owed else {
            postedThisFrame = false
            return false
        }
        owed = false
        postedThisFrame = true
        post()
        return true
    }

    /// The page window attaches again or its view changes windows (or its frames were dropped): an owed post goes
    /// now, and the frame window closes, so a window that never ticked while detached cannot hold the next drag's first
    /// post back.
    func flush() {
        postedThisFrame = false
        guard owed else { return }
        owed = false
        post()
    }
}

extension CEFHostView {
    /// Tells the tracker about moves AppKit does not report (layer
    /// transforms, manual frame animation in an ancestor).
    func postGeometryChange() { // perf-hot: 0.2ms cef-geometry (each post makes the fork re-place one page window)
        // A drag's first move of this page detaches its window before the fork re-places it (``pageWillMoveInMotion()``).
        // Only a post that comes with a move of the view in its window: a post for an occlusion or clip change moves nothing.
        (superview as? CEFTabContentView)?.pageWillMoveInMotion(postedBy: self)
        // Before the fork's update: a view now wholly outside its window detaches its page, so the fork never orders
        // a page window in 100,000 points off the window (a window share of it then gets no frame).
        layerHosting.placementChanged()
        invalidateOcclusionMemo()
        // Something the key does not see may have changed (an own occlusion, a direct post): the next frame builds in full.
        readPlacement = nil
        // A page detached for a divider drag takes at most one tracker update a display frame (``CEFGeometryPostCoalescer``).
        postCoalescer.request(coalesce: layerHosting.isDetached && layerHosting.inResizeMotion)
    }

    /// The fork's tracker update itself (`CmuxParentViewGeometryDidChange`), now or at the next display frame.
    func sendGeometryPost() { // perf-hot: 0.2ms cef-geometry (each post makes the fork re-place one page window)
        Self.trackerStats.geometryPosts += 1
        let wasSending = isSendingGeometryPost
        isSendingGeometryPost = true
        defer {
            isSendingGeometryPost = wasSending
            if !wasSending { inFlightClipInputs = nil }
        }
        NotificationCenter.default.post(name: CEFHostView.geometryDidChange, object: self)
    }
}
