public import AppKit
public import CoreGraphics

/// A page in a workspace that draws its own frames (a chat's web page, a terminal). Parked with its workspace,
/// it draws nothing, and shown again it shows the last frame it drew, at the size it drew it, until
/// it lays out again; except one that ``dropsFrameWhileParked``.
@MainActor
public protocol WorkspacePageRedrawing: AnyObject {
    /// It drew before. One that has not covers itself with its own loading state.
    var hasDrawnFrame: Bool { get }
    /// Whether this page needs a redraw on reveal (size/scale mismatch against target or purged volatile frame).
    var needsRevealRedraw: Bool { get }
    /// Runs `body` once it drew at the size it shows at after the next layout.
    func whenRedrawn(_ body: @escaping () -> Void)
    /// The layout that gives it the size it shows at is done (`WorkspaceFirstFrame.whenReady`): a page that
    /// learns of its new size only from that layout (a terminal) answers now when it has nothing more to draw.
    func revealLayoutDone()
    /// Shown again after its workspace was parked, it shows no frame until it draws a new one, at any size: an in-tree
    /// Chromium page (``InTreePages``) is told it is hidden while parked, and Chromium drops a hidden page's frame, so the
    /// first frames back showed the pane's bare ground (a gray flash on every workspace switch, 2026-12-03). The window
    /// keeps the outgoing workspace until it drew (``whenFrameShown(_:)``), as for a resize.
    var dropsFrameWhileParked: Bool { get }
    /// Runs `body` once it drew a frame while shown (``dropsFrameWhileParked``).
    func whenFrameShown(_ body: @escaping () -> Void)
}

extension WorkspacePageRedrawing {
    public var needsRevealRedraw: Bool { false }
    public func revealLayoutDone() {}
    public var dropsFrameWhileParked: Bool { false }
    public func whenFrameShown(_ body: @escaping () -> Void) { body() }
}

/// A view that sizes and lays out its subtree at exact target bounds and scale BEFORE unhiding or
/// joining a window, so `viewDidUnhide` / `viewDidMoveToWindow` never sees stale parked bounds.
@MainActor
public protocol RevealPreparable: AnyObject {
    func prepareForReveal(targetRect: CGRect, scale: CGFloat)
}

/// A container that may hold a view deferred by `WindowEntryHandoff` until it enters a window,
/// or knows its expected reveal content size before layout runs.
@MainActor
public protocol RevealPendingHosting: AnyObject {
    var pendingRevealView: NSView? { get }
    var expectedContentSizeForReveal: CGSize? { get }
}
