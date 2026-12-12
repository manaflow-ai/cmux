import AppKit
import CmuxNextDesign

/// Expanded rows (`sidebar.density`, cx-13w3; T3 Code / Codex style): the
/// text lines stack centered in the head, and an expanded row's icon and
/// trailing marks center on the title's line instead of on the head. The
/// age of the last change sits on that line at rest (the hover actions draw
/// over it), and the second and meta lines run under the marks to the row's end.
extension WorkspaceRowView {
    /// The title and line heights, the flipped y the stack starts at, and the
    /// y the icon and trailing marks center on.
    func textMetrics(head b: NSRect) -> (title: CGFloat, line: CGFloat, top: CGFloat, center: CGFloat) {
        let th = ceil(title.intrinsicContentSize.height)
        // Each detail line adds exactly its own height (`SidebarDensityTokens.rowHeightWithSubtitle`), with no gap
        // between stacked lines; the labels' own line spacing separates them.
        let sh = SidebarStyle.detailLineHeight
        let lines = Self.stackedDetailLines(expanded: isExpanded, subtitle: hasSubtitle, meta: hasMeta)
        let stackTop = (b.height - th - CGFloat(lines) * sh) / 2
        // The title centers its capitals on its line of the stack (#27598).
        let titleCenter = stackTop + th / 2
        // A browser density places the baseline as its tab does (`SidebarStyle.capCenteredBaseline`); the marquee label
        // draws its baseline one ascender, on a whole pixel, under its top (`titlePenOrigin`).
        let scale = window?.backingScaleFactor ?? 2
        let top = SidebarStyle.capCenteredBaseline(title.font, centerY: titleCenter, scale: scale).map { $0 - (title.font.ascender * scale).rounded() / scale }
            ?? SidebarStyle.columns(rowWidth: b.width).textOriginY(centerY: titleCenter, baseline: title.font.ascender,
                                                                 capHeight: title.font.capHeight)
        // The icon and the trailing marks center on the whole row, one line or two (Leo 2026-10-14: "wait that's
        // not centered? why is it superscript?"); only an expanded row puts them on its title's line.
        return (th, sh, top, isExpanded ? titleCenter : b.midY)
    }

    var hasMeta: Bool { !metaLabel.stringValue.isEmpty }

    /// The detail lines the title stacks with. An expanded row is always two lines tall (`SidebarLayoutMetrics.rowStep`), so
    /// it stacks its title over one detail line's room even while it has none: a summary or preview arriving late (a chat's
    /// first message, a notification's text) fills that room and never moves the title, the icon or the trailing marks,
    /// which center on the title's line (Leo 2026-11-24: "we need to have more things decoupled from possible shifts").
    /// A third line (meta) grows the row by itself, and the title stays where it was.
    static func stackedDetailLines(expanded: Bool, subtitle: Bool, meta: Bool) -> Int {
        let lines = (subtitle ? 1 : 0) + (meta ? 1 : 0)
        return expanded ? max(1, lines) : lines
    }

    /// Lays out the age (or a one-line status) left of `trailing` and returns the new trailing edge.
    func layoutTime(trailing: CGFloat, cy: CGFloat, height: CGFloat) -> CGFloat {
        timeLabel.isHidden = timeText == nil || isShowingPlaceholder
        guard !timeLabel.isHidden else { return trailing }
        // The text's own width too: a time today ("1:26 AM") came out a few points short and ended in "…".
        // A status there (`trailingStatus`) truncates at 40% of the row; the name keeps the rest.
        let w = min(ceil(max(timeLabel.intrinsicContentSize.width, timeLabel.attributedStringValue.size().width + 2 * Self.labelInset)),
                    (bounds.width * 0.4).rounded(.down))
        let columns = SidebarStyle.columns(rowWidth: layoutBounds.width)
        timeLabel.frame = columns.trailingFrame(before: trailing, centerY: cy, size: CGSize(width: w, height: height))
        timeLabel.frame.origin.y = SidebarStyle.textY(timeLabel, centerY: cy)
        return columns.trailingEdge(before: timeLabel.frame)
    }

    /// The hover pin, with the menu button (hover, not renaming): left of it, fading in and out in place with it, on
    /// every row the App wires a pin to (`SidebarModel.workspacePin`), at every density. Pin on an unpinned row, Unpin
    /// on a pinned one (David Beyer 2026-11-20: pinning by drag is awkward). No row draws a pin at rest (Leo
    /// 2026-10-21: "no empty pin symbol by default"). Returns its minX while it shows.
    func layoutPin(rowWidth: CGFloat, showMore: Bool, moreFrame: NSRect, control: CGFloat, fades: Bool) -> CGFloat? {
        // The pin state is read only while the controls show: a row at rest asks nothing. A row whose leading pin is its
        // own Unpin shows no second one here (one pin per row, as a loose pinned row, `SidebarItemRowView+HoverActions`).
        let pinned = showMore && pinToggle?.button.isHidden != false ? isPinned?() : nil
        setHoverShown(pinSlot, pinned != nil, fades: fades)
        guard let pinned else { return nil }
        pinSlot.made.map { applyPin($0, pinned: pinned) }
        if SidebarTunables.rowCloseSpot.value.atEnd {
            let center = SidebarStyle.trailingColumnCenterX(rowWidth: rowWidth)
            let nextSlot = Int(round((center - moreFrame.midX) / SidebarStyle.trailingSlotPitch)) + 1
            pinSlot.frame = trailingActionFrame(rowWidth: rowWidth, cy: moreFrame.midY, control: control, minimumSlot: nextSlot)
        } else {
            pinSlot.frame = moreFrame.offsetBy(dx: -SidebarStyle.trailingSlotPitch, dy: 0)
        }
        return pinSlot.frame.minX
    }

    /// The title, the second line and the meta line, top to bottom from `top`.
    func layoutTextLines(x: CGFloat, inset: CGFloat, titleWidth: CGFloat, width: CGFloat, head b: NSRect,
                         top: CGFloat, title th: CGFloat, line sh: CGFloat) {
        title.frame = NSRect(x: x + inset, y: top, width: titleWidth, height: th)
        let lineWidth = isExpanded ? max(0, b.width - Metrics.space3 - x) : width
        // The second and meta lines stack under the title's line box, so a two-line row keeps a one-line row's room
        // below its last line (Leo 2026-10-20, `SidebarRowLineSpacingTests`). Stepping them by the title's capital
        // center instead put the second line about a point lower and ate that room.
        subtitle.isHidden = !hasSubtitle
        subtitle.frame = NSRect(x: x, y: top + th, width: lineWidth, height: sh)
        metaLabel.isHidden = !hasMeta
        metaLabel.frame = NSRect(x: x, y: hasSubtitle ? subtitle.frame.maxY : top + th, width: lineWidth, height: sh)
    }
}
