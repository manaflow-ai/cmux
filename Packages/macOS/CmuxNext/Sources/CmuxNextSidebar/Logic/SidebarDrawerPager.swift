import CoreGraphics
import CmuxNextDesign

/// Interactive 1:1 horizontal swipe physics for the left sidebar drawer.
///
/// `progress` runs from 0 (normal workspace sidebar) to 1 (drawer open with mode rail and detail).
/// On a left-hand sidebar, swiping fingers to the right (`deltaX > 0`, pulling the drawer in from
/// the left edge) increases `progress`; swiping fingers to the left (`deltaX < 0`) closes it.
/// On a right-hand sidebar, the directions mirror.
nonisolated struct SidebarDrawerPager: Equatable, Sendable {
    /// Minimum flick velocity (in drawer widths per second) that decides open vs close on release.
    static let flickVelocity: CGFloat = 0.65
    /// Progress threshold when dragging open without a fast flick.
    static let openThreshold: CGFloat = 0.28
    /// Progress threshold when dragging closed without a fast flick.
    static let closeThreshold: CGFloat = 0.72

    let startOpen: Bool
    /// Unclamped drag position in `[0, 1]` plus overscroll outside it.
    private(set) var raw: CGFloat

    init(isOpen: Bool, initialProgress: CGFloat? = nil) {
        startOpen = isOpen
        raw = initialProgress ?? (isOpen ? 1 : 0)
    }

    /// Clamped visual progress in `[0, 1]`.
    var progress: CGFloat { min(max(raw, 0), 1) }

    /// Applies one horizontal trackpad scroll delta (`deltaX` in points, positive = fingers right).
    mutating func drag(by deltaX: CGFloat, width: CGFloat, side: SidebarSide) {
        guard width > 0 else { return }
        let signed = side == .left ? deltaX : -deltaX
        raw = min(max(raw + signed / width, -0.05), 1.05)
    }

    /// Whether releasing the gesture with horizontal finger velocity (points/sec) should settle open.
    func targetOpen(velocity: CGFloat, width: CGFloat, side: SidebarSide) -> Bool {
        guard width > 0 else { return startOpen }
        let signedVelocity = (side == .left ? velocity : -velocity) / width
        if abs(signedVelocity) >= Self.flickVelocity {
            return signedVelocity > 0
        }
        return progress >= (startOpen ? Self.closeThreshold : Self.openThreshold)
    }
}
