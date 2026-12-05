public import AppKit

/// The toolbar band's buttons after its sidebar toggle (Back, Forward, the apps' items): one view over the band, with a
/// presence of its own under the band's. Where the buttons show with the sidebar alone
/// (``OmnibarPlacement/bandTrailPresence(band:sidebar:)``), they close up toward the toggle's slot and fade as one
/// while the toggle stays. The view takes no press of its own: a press off its buttons is the band's, or the toggle's
/// under it. A button that joins or leaves (an app's item) lays the band out again, and the window root, which sizes
/// the band from its buttons.
public final class TitlebarBandTrail: NSView {
    /// How much of the trail shows, 0 to 1: the band's presence, or less.
    public var presence: CGFloat = 1 {
        didSet { if presence != oldValue { superview?.needsLayout = true } }
    }
    /// The trail shows with the sidebar alone: at 0 it is hidden, so it leaves the key loop and the accessibility
    /// tree, as the + of a hidden sidebar does.
    public var showsWithSidebar = false {
        didSet { if showsWithSidebar != oldValue { superview?.needsLayout = true } }
    }

    /// The band's width now: `band` of the toggle's slot and ``presence`` of the slots after it.
    /// - Parameter slots: The band's buttons at full width, the toggle first.
    /// - Parameter band: The band's presence.
    public func bandWidth(_ slots: TopRowSpacing.Slots, band: CGFloat) -> CGFloat {
        Self.bandWidth(slots, band: band, trail: presence)
    }

    /// The band's width with `band` of the toggle's slot and `trail` of the slots after it.
    /// - Parameter slots: The band's buttons at full width, the toggle first.
    /// - Parameter band: The band's presence.
    /// - Parameter trail: The trail's presence.
    public static func bandWidth(_ slots: TopRowSpacing.Slots, band: CGFloat, trail: CGFloat) -> CGFloat {
        let toggle = toggleEnd(slots)
        return trail == band ? slots.width * band : toggle * band + (slots.width - toggle) * trail
    }

    /// The band's width at its widest in the sidebar's state now: the whole band, or the toggle's slot where the
    /// trail shows with the sidebar alone and the sidebar is hidden. What keeps clear of the open band keeps clear of
    /// this (the Home page's top row).
    /// - Parameter slots: The band's buttons at full width, the toggle first.
    /// - Parameter sidebarHidden: Whether the sidebar is hidden.
    public static func reach(_ slots: TopRowSpacing.Slots, sidebarHidden: Bool) -> CGFloat {
        bandWidth(slots, band: 1, trail: OmnibarPlacement.bandTrailPresence(band: 1, sidebar: sidebarHidden ? 0 : 1))
    }

    /// Places the band's buttons and this view over them: the toggle at `band`, the buttons after it at ``presence``,
    /// closed up toward the toggle's slot. With the two equal, every frame is ``TopRowSpacing/Slots/frames(presence:height:)``.
    /// - Parameter buttons: The band's buttons in `slots`' order, the toggle first.
    /// - Parameter slots: The buttons at full width.
    /// - Parameter band: The band's presence.
    /// - Parameter bounds: The band's bounds.
    public func place(_ buttons: [NSView], in slots: TopRowSpacing.Slots, band: CGFloat, bounds: NSRect) {
        frame = bounds
        alphaValue = band > 0 ? min(1, presence / band) : 1 // under the band's own fade
        isHidden = showsWithSidebar && presence == 0
        let toggle = Self.toggleEnd(slots)
        for (index, (button, frame)) in zip(buttons, slots.frames(presence: band, height: bounds.height)).enumerated() {
            var frame = frame
            if index > 0, presence != band {
                frame.origin.x = toggle * band + (slots.frames[index].x - toggle) * presence
                frame.size.width = slots.frames[index].width * presence
            }
            button.frame = frame
        }
    }

    /// Where the toggle's slot ends: the trail starts there.
    private static func toggleEnd(_ slots: TopRowSpacing.Slots) -> CGFloat { slots.frames.first.map { $0.x + $0.width } ?? 0 }

    override public func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    override public func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        placeAgain()
    }

    override public func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        placeAgain()
    }

    private func placeAgain() {
        superview?.needsLayout = true
        superview?.superview?.needsLayout = true
    }
}

/// A view that tracks the pointer but never takes a click.
public final class PassThroughView: NSView {
    override public func hitTest(_ point: NSPoint) -> NSView? { nil }
}
