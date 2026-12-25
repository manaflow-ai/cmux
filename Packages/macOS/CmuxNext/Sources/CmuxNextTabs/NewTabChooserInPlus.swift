import AppKit
import CmuxNextDesign

/// The + ⌄ with no idle room kept for a hidden ⌄ (Leo 2026-12-14: "let's do the chevron hiding until you hover over
/// the + sign thing!!! so we dont have so much unnecessary gap on the inner panes! the rightmost pane can still have
/// a draggable area... but the chevron should be revealed on hover of the + sign and not take up space otherwise!"):
/// with `tabs.chevronOnHover` (the default), the strip reserves only the + button's width. On hover of +, focus, or an
/// open menu, ⌄ reveals beside + whenever room exists to its right (every rightmost pane and any uncrowded inner pane).
/// On a crowded inner pane where `endGap` is narrower than a full segment, ⌄ expands into the available space right of +
/// up to `strip.bounds.width` (never overlapping `PaneToolbarView`'s `···`), keeping + stationary with zero shift.
@MainActor
enum NewTabChooserInPlus {
    /// Hover-only chooser mode: the strip reserves zero idle width for ⌄.
    static func applies(_ strip: TabStripView) -> Bool { strip.showsTypeChooser && TabTunables.chevronOnHover.value }

    /// The ⌄ segment's width beside the +.
    static func segmentWidth(_ strip: TabStripView) -> CGFloat {
        switch strip.trailingButtons {
        case .circles: strip.metrics.newTabButtonWidth
        case .split: TabTrailingButtons.splitChevronWidth(plusWidth: strip.metrics.newTabButtonWidth)
        case .plates, .glyphs, .merged: Metrics.smallIconSize + Metrics.space2
        }
    }

    /// Minimum width of ⌄ in compact mode on a crowded inner pane: fits the ⌄ glyph with a tight `space1` margin so
    /// ⌄ sits cleanly in the trailing room right of + with >= 2 pt glyph clearance and 0.0 pt shift at every density.
    static func inlineWidth(_ strip: TabStripView) -> CGFloat { (PlusButtonLook.chevronHalfWidth * 2 + Metrics.space1).rounded(.up) }

    /// True only when hover-only mode is active and there is not enough strip width right of + for a full-width ⌄.
    static func isInline(beside buttonFrame: CGRect, in strip: TabStripView) -> Bool {
        applies(strip) && buttonFrame.maxX + segmentWidth(strip) > strip.bounds.width + 0.5
    }

    /// Current compact/inline state from the strip's laid-out + frame.
    static func isInline(_ strip: TabStripView) -> Bool {
        isInline(beside: strip.newTabButton.frame, in: strip)
    }

    /// Computes ⌄'s frame beside + (or tucked into the trailing room up to `strip.bounds.width` on a crowded inner
    /// pane), whether it is in compact/inline mode, and how many points it overlaps `buttonFrame`'s trailing edge.
    static func placement(beside buttonFrame: CGRect, in strip: TabStripView) -> (frame: CGRect, inline: Bool, overlap: CGFloat) {
        let segWidth = segmentWidth(strip)
        let inline = isInline(beside: buttonFrame, in: strip)
        guard inline else {
            return (CGRect(x: buttonFrame.maxX, y: buttonFrame.minY, width: segWidth, height: buttonFrame.height), false, 0)
        }
        let minWidth = inlineWidth(strip)
        let trailingRoom = max(0, strip.bounds.width - buttonFrame.maxX)
        let width = min(segWidth, max(minWidth, trailingRoom))
        let maxX = min(buttonFrame.maxX + segWidth, strip.bounds.width)
        let minX = max(buttonFrame.minX, maxX - width)
        let menuFrame = CGRect(x: minX, y: buttonFrame.minY, width: max(0, maxX - minX), height: buttonFrame.height)
        let overlap = max(0, buttonFrame.maxX - menuFrame.minX)
        return (menuFrame, true, overlap)
    }

    /// The ⌄'s frame beside (or compactly tucked right of) the + at `buttonFrame`, syncing button look.
    static func frame(beside buttonFrame: CGRect, in strip: TabStripView) -> CGRect {
        let placed = placement(beside: buttonFrame, in: strip)
        applyLook(placed, beside: buttonFrame, to: strip)
        return placed.frame
    }

    /// A hidden ⌄ never intercepts clicks or window drags while unhovered.
    static func hits(_ strip: TabStripView) -> Bool { !applies(strip) || strip.newTabMenuButton.alphaValue > 0 }

    /// Syncs the ⌄'s inline/split look; true while the strip, not its HoverReveal, owns the ⌄'s alpha.
    static func sync(_ strip: TabStripView) -> Bool {
        let buttonFrame = strip.newTabButton.frame
        let placed = placement(beside: buttonFrame, in: strip)
        applyLook(placed, beside: buttonFrame, to: strip)
        return HoverReveal.owner(of: strip.newTabMenuButton) == nil
    }

    /// Shows or hides the ⌄ without shifting + whenever room exists between +'s stroke and ⌄'s stroke.
    static func reveal(_ shows: Bool, in strip: TabStripView) {
        let next: CGFloat = shows ? 1 : 0
        if strip.newTabMenuButton.alphaValue != next {
            strip.newTabMenuButton.alphaValue = next
            strip.newTabMenuButton.syncPointerHover()
        }
        let buttonFrame = strip.newTabButton.frame
        let placed = placement(beside: buttonFrame, in: strip)
        lean(placed, beside: buttonFrame, in: strip)
    }

    private static func applyLook(_ placed: (frame: CGRect, inline: Bool, overlap: CGFloat), beside buttonFrame: CGRect, to strip: TabStripView) {
        if strip.newTabMenuButton.inline != placed.inline { strip.newTabMenuButton.inline = placed.inline }
        let split = strip.showsTypeChooser && strip.trailingButtons == .split
        if strip.newTabButton.splitSegment != split { strip.newTabButton.splitSegment = split }
        let inset = split ? placed.overlap : 0
        if strip.newTabButton.trailingFillInset != inset { strip.newTabButton.trailingFillInset = inset }
        lean(placed, beside: buttonFrame, in: strip)
    }

    private static func lean(_ placed: (frame: CGRect, inline: Bool, overlap: CGFloat), beside buttonFrame: CGRect, in strip: TabStripView) {
        guard placed.inline, strip.newTabMenuButton.alphaValue > 0 else {
            if strip.newTabButton.glyphLean != 0 { strip.newTabButton.glyphLean = 0 }
            return
        }
        // Keep + dead-center (0 pt shift) whenever ⌄ clears +'s right stroke by at least 2 pt (every normal pane).
        // Only if a synthetic zero-endGap strip would literally overlap strokes apply the minimal lean needed.
        let minClearLeft = buttonFrame.midX + Metrics.addGlyphExtent / 2 + 2
        let chevronLeft = placed.frame.midX - PlusButtonLook.chevronHalfWidth
        let target: CGFloat = chevronLeft >= minClearLeft ? 0 : (minClearLeft - chevronLeft).rounded(.up)
        if strip.newTabButton.glyphLean != target { strip.newTabButton.glyphLean = target }
    }
}
