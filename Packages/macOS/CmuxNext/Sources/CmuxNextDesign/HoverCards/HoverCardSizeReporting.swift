public import AppKit
import CmuxNextDesignTokens

/// A body that knows its own fitting size (Show details and Hide details of the sidebar's workspace card): the panel
/// takes that size instead of measuring the card's content with `fittingSize`, whose temporary layout engine was most of
/// a details press's main-thread work (58% in a sampled profile on cmux-lawrence-2, Lawrence 2026-11-18).
@MainActor
public protocol HoverCardSizeReporting: AnyObject {
    /// The body's fitting size in the state it is in now, or nil: the panel measures it.
    var reportedFittingSize: CGSize? { get }
    /// The card rests: the body may measure the sizes a next change will ask for (after this frame's commit, off any
    /// press).
    func prepareSizes()
    /// Caps the card's expanded height to the vertical room below a pinned top edge (`maxHeight`),
    /// within the enclosing visible room (`roomHeight`), so details scroll inside instead of yanking
    /// the card upward. Passing `nil` clears any cap.
    func setMaxCardHeight(_ maxHeight: CGFloat?, roomHeight: CGFloat?)
}

public extension HoverCardSizeReporting {
    func setMaxCardHeight(_ maxHeight: CGFloat?, roomHeight: CGFloat?) {}
}

/// Pure helpers that keep a `.besideRow` hover card's top edge pinned during in-place refits
/// (Show/Hide details) and avoid stale-height shrink morphs when switching to a shorter sidebar card.
@MainActor
enum HoverCardRefitPin {
    /// True when retargeting a `.besideRow` card should size tightly at once instead of morphing
    /// from the previous card's taller height (which leaves empty blank space below Show details).
    static func shouldSkipRowMorph(placement: HoverCardPlacement, sameBody: Bool, fadesBodies: Bool,
                                   previous: CGRect, restHeight: CGFloat) -> Bool {
        placement == .besideRow && (sameBody || (!fadesBodies && previous.height > restHeight + 0.5))
    }

    /// Top edge to pin during an in-place refit of a `.besideRow` card.
    static func pinnedTop(for placement: HoverCardPlacement, before: CGRect,
                          beforePlacement: HoverCardPlacement) -> CGFloat? {
        guard before.height > 0, beforePlacement != .above, placement == .besideRow else { return nil }
        return before.maxY
    }

    /// The vertical room `placement` clamps into (screen coordinates, y up).
    static func verticalRoom(for placement: HoverCardPlacement, screen: NSScreen?, window: CGRect?) -> CGRect? {
        guard let screen else { return nil }
        if placement == .besideRow {
            return HoverCardEscapeGeometry.room(visible: screen.visibleFrame, window: window, margin: Metrics.space2)
        }
        var area = screen.visibleFrame
        if let window {
            let onScreen = window.intersection(screen.frame)
            if !onScreen.isNull, !onScreen.isEmpty { area = area.union(onScreen) }
        }
        let room = area.insetBy(dx: Metrics.space2, dy: Metrics.space2)
        if placement == .beside, let window {
            let inWindow = room.intersection(window.insetBy(dx: Metrics.space2, dy: Metrics.space2))
            if !inWindow.isNull, inWindow.height > 0 { return inWindow }
        }
        return room
    }

    /// The room that caps a card's body with no screen (a Mac without a display): the parent window alone still
    /// bounds a sidebar card's details.
    static func roomWithoutScreen(for placement: HoverCardPlacement, window: CGRect?) -> CGRect? {
        placement == .besideRow ? window : nil
    }

    /// Communicates the available vertical height to a size-reporting body before measuring.
    static func applyBodyHeightCap(body: NSView?, leavingBody: NSView?, pinnedTop: CGFloat?, room: CGRect?) {
        guard leavingBody == nil, let reporting = body as? HoverCardSizeReporting else { return }
        if let pinnedTop, let room {
            let availableBelowTop = min(room.height, max(0, pinnedTop - room.minY))
            reporting.setMaxCardHeight(availableBelowTop, roomHeight: room.height)
        } else {
            reporting.setMaxCardHeight(room?.height, roomHeight: room?.height)
        }
    }

    /// Computes a pinned y origin (and updated escape geometry) when a refitted `.besideRow` card
    /// fits below `pinnedTop` or only spends the `space2` screen margin inside window and screen.
    static func pinnedOriginY(for currentY: CGFloat, placement: HoverCardPlacement, restingPlacement: HoverCardPlacement,
                              anchor: CGRect, size: CGSize, pinnedTop: CGFloat?, previousHeight: CGFloat?,
                              room: CGRect?, screen: NSScreen?, window: CGRect?, scale: CGFloat,
                              escapeGeometry: inout HoverCardEscapeGeometry?) -> CGFloat {
        guard let pinnedTop, placement == .besideRow, restingPlacement != .above else { return currentY }
        let anchorTop = (anchor.maxY * scale).rounded() / scale
        let growingOrSame = previousHeight.map { size.height >= $0 - 0.5 } ?? true
        let wantsPin = growingOrSame || pinnedTop <= anchorTop + 0.5
        guard wantsPin, abs((currentY + size.height) - pinnedTop) > 0.01 else { return currentY }
        let y = pinnedTop - size.height
        let fitsRoom = room.map { y >= $0.minY - 0.5 } ?? true
        let fitsMargin = room.map { y >= $0.minY - Metrics.space2 } ?? true
        let fitsScreen = screen.map { y >= $0.visibleFrame.minY } ?? true
        let fitsWindow = window.map { y >= $0.minY } ?? true
        guard fitsRoom || (fitsMargin && fitsScreen && fitsWindow) else { return currentY }
        escapeGeometry = escapeGeometry?.movingCard(toY: y)
        return y
    }
}
