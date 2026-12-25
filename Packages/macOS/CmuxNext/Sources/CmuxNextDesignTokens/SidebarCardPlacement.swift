public import CoreGraphics
public import Foundation

/// Where the sidebar's Updated card rests: at the bottom card slot (its first place), or at the top
/// of the list, under the titlebar row (Leo 2026-11-07: "you can drag that up to the top").
public nonisolated enum SidebarCardAnchor: String, Sendable {
    case top, bottom
}

/// One report of the Updated card's drag, in points: how far the page holds it from where it rests,
/// and on its release, the anchor it settles at.
public nonisolated struct SidebarCardDrag: Equatable, Sendable {
    public var offset: CGPoint
    public var drop: SidebarCardAnchor?

    public init(offset: CGPoint, drop: SidebarCardAnchor? = nil) {
        self.offset = offset
        self.drop = drop
    }
}

/// Where the Updated card rests and the room, in points, from its top edge up to the farthest it may
/// rest (`above`) and from its bottom edge down (`below`).
public nonisolated struct SidebarCardPlace: Equatable, Sendable {
    public var anchor: SidebarCardAnchor
    public var above: CGFloat
    public var below: CGFloat

    public init(anchor: SidebarCardAnchor, above: CGFloat, below: CGFloat) {
        (self.anchor, self.above, self.below) = (anchor, above, below)
    }
}
