public import AppKit
public import CmuxNextDesignTokens

public typealias SidebarCardAnchor = CmuxNextDesignTokens.SidebarCardAnchor
public typealias SidebarCardDrag = CmuxNextDesignTokens.SidebarCardDrag
public typealias SidebarCardPlace = CmuxNextDesignTokens.SidebarCardPlace

/// One React surface the App mounts in a sidebar host (a page view). The
/// page reports its content height; the host sizes itself to it.
@MainActor
public protocol SidebarSurfaceIsland: AnyObject {
    var view: NSView { get }
    /// The content's height in points; 0 until the surface has content.
    var contentHeight: CGFloat { get }
    /// The content's height `width` points wide, for the layout pass that gives it that width: a native card
    /// wraps its words at the sidebar's width in the same pass (no frame late while the divider drags).
    func contentHeight(width: CGFloat) -> CGFloat
    /// The content's own width in points (the popover is as wide as its lines); 0 when the page
    /// fills the width it is given.
    var contentWidth: CGFloat { get }
    /// The content height changed.
    var onHeightChange: (() -> Void)? { get set }
    /// The page ran one of its actions (the popover then closes).
    var onAction: (() -> Void)? { get set }
    /// The page's x: the host sends its card's dismiss intent (one path for every card's x).
    var onDismiss: (() -> Void)? { get set }
    /// The sidebar went away: the page cancels its subscriptions.
    func close()
    /// The room, in points, the Updated card's open hover preview needs above its slot's bottom
    /// (the card and the preview's rows); 0 while the preview is closed.
    var overlayHeight: CGFloat { get }
    /// The height, in points, the Updated card's hover preview has once open; 0 from the moment it
    /// starts to close. The host's glass behind the page runs the page's motion to it.
    var previewHeight: CGFloat { get }
    /// The Updated card's title line's middle, in points down from the top of the card's own box; 0 until
    /// the page reports it (the host then keeps its x in the card's corner).
    var titleLineMid: CGFloat { get }
    /// The Updated card's words were final at its last report (its notes
    /// answered); the host holds its remembered height only until then. False for a page that does not say:
    /// the hold stays, as before.
    var contentSettled: Bool { get }
    /// Points per CSS px of the page (its interface scale); 1 for a native surface.
    var zoom: CGFloat { get }
    /// The surface paints its own glass at rest. False for a native card: the host's glass is then its
    /// one glass always, so its edge is the Swift glass's edge.
    var paintsOwnGlass: Bool { get }
    /// Tells the page whether the pointer is on its view (the host's tracking area): WebKit sends a
    /// page no pointer moves while another of the app's windows, a Chromium page's, has the key.
    func setPointerInside(_ inside: Bool)
    /// The person drags the Updated card (its page runs the drag): where it is held from its rest,
    /// and where it settles once let go.
    var onDrag: ((SidebarCardDrag) -> Void)? { get set }
    /// Tells the page where the card rests and how far it may be dragged.
    func setPlace(_ place: SidebarCardPlace)
    /// A picture of the page as it draws now, clear areas kept clear, at its view's size; nil when there is none.
    /// The Updated card keeps it for the next launch's first frame (``SidebarUpdatedCardPicture``).
    func picture() async -> CGImage?
}

extension SidebarSurfaceIsland {
    public var contentWidth: CGFloat { 0 }
    public func contentHeight(width: CGFloat) -> CGFloat { contentHeight }
    public var overlayHeight: CGFloat { 0 }
    public var previewHeight: CGFloat { 0 }
    public var titleLineMid: CGFloat { 0 }
    public var contentSettled: Bool { false }
    public var zoom: CGFloat { 1 }
    public var paintsOwnGlass: Bool { true }
    public func setPointerInside(_ inside: Bool) {}
    public var onDrag: ((SidebarCardDrag) -> Void)? {
        get { nil }
        set {}
    }
    public func setPlace(_ place: SidebarCardPlace) {}
    /// The page view's picture when it can take one (``ClearAreaPicturing``, a page in the App).
    public func picture() async -> CGImage? { await (view as? any ClearAreaPicturing)?.clearAreaPicture() }
}
