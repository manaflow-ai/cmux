import AppKit
import CmuxNextDesign

/// A row name that fades its clipped end and scrolls on hover, as a workspace row's title does
/// (`WorkspaceRowView.title`), for the rows that lay their name out as a `ChromeLabel`: a pinned row
/// (`SidebarItemRowView`) and a group header (`GroupHeaderRowView`). Those ended a long name in an ellipsis and never
/// scrolled (Lawrence 2026-12-08: "pinned workspaces have ... and on hover it doesnt marquee").
///
/// The `ChromeLabel` stays the layout's source (its frame, baseline, the inline rename's pen origin, tests) but draws
/// nothing; this label draws its text on the same baseline and from the same first glyph.
@MainActor
final class SidebarMarqueeTitle {
    let label = MarqueeLabel(gate: Motion.sidebar)
    /// A hover asked for the marquee: it starts once the next `sync` has laid the label out.
    private var startsOnSync = false

    /// Puts the marquee label over `source` in `row`; `source` stops drawing (`sync`).
    func install(over source: ChromeLabel, in row: NSView) {
        source.alphaValue = 0
        row.addSubview(label, positioned: .above, relativeTo: source)
    }

    /// The row's hover changed. Hovering asks for the marquee (after the next layout); leaving ends it.
    func hoverChanged(_ hovering: Bool) {
        startsOnSync = hovering
        if !hovering { label.stopMarquee() }
    }

    /// Call inside the owner's `performWithTheme`, after it set `source`'s ink.
    func syncInk(from source: ChromeLabel) {
        label.textColor = source.textColor ?? .labelColor
    }

    /// Draws `source`'s text where `source` would: its first glyph, its baseline, its text width (the frame without
    /// the cell's side padding). `fadeStart` is the x after the row's leading glyph: the leading fade of a marquee
    /// runs across the room between it and the text, never over the glyph. Call at the end of the owner's `layout()`.
    /// Not `enabled` (a look whose label is centered or wraps): `source` draws itself and the marquee hides.
    func sync(to source: ChromeLabel, fadeStart: CGFloat, enabled: Bool = true) {
        source.alphaValue = enabled ? 0 : 1
        label.isHidden = !enabled || source.isHidden || source.frame.width <= 0
        guard !label.isHidden else {
            label.stopMarquee()
            return
        }
        label.font = source.font ?? SidebarStyle.titleFont
        label.stringValue = source.stringValue
        let text = source.alignmentRect(forFrame: source.frame)
        let scale = source.window?.backingScaleFactor ?? 2
        // `MarqueeLabel` draws its baseline one ascender (on a whole pixel) below its top (`ChromeTextLayer`).
        let ascender = (label.font.ascender * scale).rounded() / scale
        let baseline = source.frame.minY + source.firstBaselineOffsetFromTop
        label.frame = NSRect(x: text.minX, y: baseline - ascender, width: max(0, text.width),
                             height: ceil(label.intrinsicContentSize.height))
        label.leadingPadding = max(0, text.minX - fadeStart)
        label.fadeWidth = SidebarStyle.titleFadeWidth
        guard startsOnSync else { return }
        startsOnSync = false
        label.startMarquee()
    }
}
