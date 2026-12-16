import AppKit
import CmuxNextDesign

/// The + ⌄ with no idle room kept for a hidden ⌄ (Leo 2026-12-14: "let's do the chevron hiding until you hover over
/// the + sign thing!!! so we dont have so much unnecessary gap on the inner panes! the rightmost pane can still have
/// a draggable area... but the chevron should be revealed on hover of the + sign and not take up space otherwise!"):
/// with `tabs.chevronOnHover` (the default), the strip reserves only the + button's width. On hover of +, focus, or an
/// open menu, ⌄ reveals beside + whenever room exists to its right (every rightmost pane and any uncrowded inner pane)
/// and falls back inside the trailing part of +'s box only when a crowded inner pane has no room past +.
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

    /// The ⌄'s width when drawn inline inside the + box on a crowded inner pane.
    static func inlineWidth(_ strip: TabStripView) -> CGFloat { (strip.metrics.newTabButtonWidth * 0.45).rounded() }

    /// True only when hover-only mode is active and there is not enough strip width right of + for a separate ⌄.
    static func isInline(beside buttonFrame: CGRect, in strip: TabStripView) -> Bool {
        applies(strip) && buttonFrame.maxX + segmentWidth(strip) > strip.bounds.width + 0.5
    }

    /// Current inline state from the strip's laid-out + frame.
    static func isInline(_ strip: TabStripView) -> Bool {
        isInline(beside: strip.newTabButton.frame, in: strip)
    }

    /// The ⌄'s frame beside (or, when crowded on an inner pane, inside) the + at `buttonFrame`, syncing button look.
    static func frame(beside buttonFrame: CGRect, in strip: TabStripView) -> CGRect {
        let inline = isInline(beside: buttonFrame, in: strip)
        applyLook(inline: inline, to: strip)
        guard inline else {
            return CGRect(x: buttonFrame.maxX, y: buttonFrame.minY, width: segmentWidth(strip), height: buttonFrame.height)
        }
        let side = inlineWidth(strip)
        return CGRect(x: buttonFrame.maxX - side, y: buttonFrame.minY, width: side, height: buttonFrame.height)
    }

    /// A hidden ⌄ never intercepts clicks or window drags while unhovered.
    static func hits(_ strip: TabStripView) -> Bool { !applies(strip) || strip.newTabMenuButton.alphaValue > 0 }

    /// Syncs the ⌄'s inline/split look; true while the strip, not its HoverReveal, owns the ⌄'s alpha.
    static func sync(_ strip: TabStripView) -> Bool {
        applyLook(inline: isInline(strip), to: strip)
        return HoverReveal.owner(of: strip.newTabMenuButton) == nil
    }

    /// Shows or hides the ⌄, leaning the + aside only when ⌄ draws inline inside +'s box.
    static func reveal(_ shows: Bool, in strip: TabStripView) {
        let next: CGFloat = shows ? 1 : 0
        if strip.newTabMenuButton.alphaValue != next {
            strip.newTabMenuButton.alphaValue = next
            strip.newTabMenuButton.syncPointerHover()
        }
        lean(inline: strip.newTabMenuButton.inline, in: strip)
    }

    private static func applyLook(inline: Bool, to strip: TabStripView) {
        if strip.newTabMenuButton.inline != inline { strip.newTabMenuButton.inline = inline }
        let split = strip.showsTypeChooser && strip.trailingButtons == .split && !inline
        if strip.newTabButton.splitSegment != split { strip.newTabButton.splitSegment = split }
        lean(inline: inline, in: strip)
    }

    private static func lean(inline: Bool, in strip: TabStripView) {
        let shows = inline && strip.newTabMenuButton.alphaValue > 0
        let target = shows ? (inlineWidth(strip) / 2).rounded() : 0
        if strip.newTabButton.glyphLean != target { strip.newTabButton.glyphLean = target }
    }
}
