public import AppKit

/// A pane whose tab row a field can sit in: its tab strip asks it whether it starts after one.
@MainActor public protocol PaneTabRowFieldPane: NSView { var rowField: PaneTabRowFieldRow { get } }

/// The pane's side of ``PaneTabRowFieldHosting``: offers the tab row to the field of the view the pane shows, keeps
/// what the field takes, and puts the tab strip beside it. A view with no field (a terminal, a chat) gets the pane's
/// own field row there (``OmnibarPlacement/compact``). When the field's width changes (it opens, it closes, another
/// tab's field takes another width), the strip takes its new place at once, with the field.
@MainActor
public final class PaneTabRowFieldRow {
    public typealias OwnRow = NSView & PaneTabRowFieldHosting
    /// The share of the selection fill a selected tab keeps in a window that is not main; the field's fill follows.
    public nonisolated static let backgroundWindowFillShare: CGFloat = 0.55
    /// How long the fade that clips a long tab title is; the field's address fades over the same length in the row.
    public static var titleFadeWidth: CGFloat { Metrics.space6 + Metrics.space2 }
    /// From a tab's icon to its title; from the field's icon to its text in the row.
    public static var iconTitleGap: CGFloat { Metrics.compactTabs ? Metrics.space2 : (Metrics.densityToken("tabIconTitleGap") ?? Metrics.space3) }

    /// From the tabs' end to a field's buttons at the row's trailing end: twice the gap between two tabs, on the pixels
    /// of a `scale` display.
    public static func buttonsGap(scale: CGFloat) -> CGFloat { (4 * Metrics.tabBackgroundInset * scale).rounded() / max(scale, 1) }

    /// Whether `strip` starts after a field in its pane's row. A scrolled strip keeps a fade's length before the tab it
    /// brings into view, and beside a field that length read as an empty slot (30 pt against the row's 6, 2026-12-04):
    /// after a field the tab starts at the strip's edge, as its first tab does, and the edge fades only where it cuts a tab.
    public static func followsField(_ strip: NSView) -> Bool { (strip.superview as? any PaneTabRowFieldPane)?.rowField.following === strip }
    /// `strip` starts after a field in the row, or no longer (the pane's layout says, before it places the strip).
    public func note(_ strip: NSView, followsField: Bool) {
        guard followsField != (following === strip) else { return }
        following = followsField ? strip : nil
        strip.needsLayout = true // the strip's own room past + follows it (`TabStripView.titlebarTrailingRoom`)
    }

    /// Makes the pane's own field row, on its first use.
    public var makeOwnRow: (() -> OwnRow?)?
    /// Called just before a visible `ownRow` is hidden (switching to a tab with its own field, or withdrawing the row)
    /// so the shared compact field never leaves a ghost first responder or floating suggestion card behind.
    public var onHideOwnRow: ((OwnRow) -> Void)?
    /// The pane's own field row, once made.
    public private(set) var ownRow: OwnRow?
    /// The shown view lies under the tab row: its field sits in it.
    public private(set) var liesUnderRow = false
    private weak var host: (any PaneTabRowFieldHosting)?
    /// The field of a view a paint hold keeps on screen: it holds the row too, until the swap.
    private weak var kept: (any PaneTabRowFieldHosting)?
    /// What the field takes of the row; nil: no field sits in it.
    private var take: PaneTabRowFieldTake?
    /// The strip that starts after a field in the row now.
    private weak var following: NSView?
    /// The room the last field with page buttons kept at the row's end, from the pane's trailing edge. The pane's own
    /// row keeps it too: the tabs end at one place on every tab, so no tab changes width on a tab switch in a full row.
    private var endRoom: CGFloat = 0

    public init() {}

    /// The pane's own field row while it shows.
    public var shownOwnRow: OwnRow? { ownRow.flatMap { $0.isHidden ? nil : $0 } }

    /// Lays the tab row of `pane` out in `frame`: offers it to `field`, the field of the shown `content` (nil content:
    /// the pane has no row for a field now; nil field: the content has none, and the pane's own row may take it), then
    /// puts `strip` in what the field leaves. `tabs`: the tabs' top in the strip and the strip's gap before its first
    /// tab; `tools`: the width of the pane's own buttons at the row's end.
    ///
    /// `keeps`: a paint hold keeps another view on screen until `content` draws, and `keptField` is that view's field.
    /// The row then has two fields. `content`'s takes the offer unseen, so its view has its final frame and layout when
    /// it draws. The kept view's keeps the row on screen until the swap: the strip, and the pane's own row for a kept
    /// view with no field, follow it. A kept field that lost the row drew its toolbar's wide layout under the tabs.
    public func place(_ strip: NSView, in frame: NSRect, pane: NSView, content: NSView?, field: (any PaneTabRowFieldHosting)?,
                      keeps: Bool = false, keptField: (any PaneTabRowFieldHosting)? = nil, tabs: (top: CGFloat, inset: CGFloat), tools: CGFloat) {
        let placement = OmnibarPlacement.current
        var offer: PaneTabRowFieldOffer?
        if content != nil, placement != .separate, frame.height > 0 {
            offer = PaneTabRowFieldOffer(
                height: frame.height, tabTop: tabs.top, tabHeight: PaneChromeMetrics.current.tabHeight,
                leading: Self.leading(of: frame, in: pane, inset: tabs.inset), tabInset: tabs.inset, width: min(frame.width, pane.bounds.width - tools),
                trailingInset: tools, gap: Self.gap(after: frame, in: pane, inset: tabs.inset), dims: pane.window.map { !$0.isMainWindow } ?? false)
        }
        let next = content == nil ? nil : field
        let holds = keeps && content != nil
        let shown = holds ? keptField : next
        for old in [host, kept] {
            if let old, old !== next, old !== shown { _ = old.takeTabRowField(nil, from: self) }
        }
        (host, kept) = (next, holds && shown !== next ? shown : nil)
        var taken = next?.takeTabRowField(offer, from: self)
        field?.tabsDim(content != nil && (pane.window.map { !$0.isMainWindow } ?? false)) // no tabs over it: no dim
        next?.onTabRowFieldChange = { [weak pane] in pane?.needsLayout = true }
        liesUnderRow = taken != nil
        if holds, shown !== next { taken = shown?.takeTabRowField(offer, from: self) }
        take = taken
        if shown != nil, let taken, taken.trail > 0 { endRoom = tools + taken.trail } // a field with no buttons (the Markdown tab's) keeps the room, as the pane's own row
        placeOwnRow(shown == nil && placement == .compact ? offer : nil, in: frame, pane: pane, below: strip)

        let lead = take?.lead ?? 0, end = take.map { max(tools + $0.trail, endRoom) } ?? 0
        // A field's buttons end before the pane's own (`tools`) and lie over the slot the strip keeps for other tabs'
        // buttons, so the tabs end at the nearer of the two: at one place on every tab with a field.
        let room = max(0, take == nil ? frame.width : min(frame.width, pane.bounds.width - frame.minX - end))
        let inset = min(lead, max(0, room - 1))
        note(strip, followsField: take != nil)
        let stripFrame = NSRect(x: frame.minX + inset, y: frame.minY, width: max(0, room - inset), height: frame.height)
        if strip.frame != stripFrame { strip.frame = stripFrame }
    }

    /// `strip` changed what a field beside or under it copies (the tabs' top, the selection fill of a window that is
    /// no longer main): its pane lays its row out again, in both layouts.
    public static func relay(from strip: NSView?) { strip?.superview?.needsLayout = true }

    /// The pane's tab row is not its own now (a browser's band holds the strip): no field sits in it.
    public func withdraw() {
        for old in [host, kept] { _ = old?.takeTabRowField(nil, from: self); old?.tabsDim(false) }
        (host, kept) = (nil, nil)
        (take, liesUnderRow) = (nil, false)
        following?.needsLayout = true
        following = nil
        if let row = ownRow, !row.isHidden { onHideOwnRow?(row); _ = row.takeTabRowField(nil, from: self); row.isHidden = true }
    }

    /// The pane's own field row takes `offer` (nil: it hides). The row is as wide as its field and the gap after it,
    /// so it covers nothing else of the tab row.
    private func placeOwnRow(_ offer: PaneTabRowFieldOffer?, in frame: NSRect, pane: NSView, below strip: NSView) {
        if offer != nil, ownRow == nil, let made = makeOwnRow?() {
            ownRow = made
            pane.addSubview(made, positioned: .below, relativeTo: strip)
        }
        guard let row = ownRow else { return }
        guard let offer else {
            if !row.isHidden { onHideOwnRow?(row); _ = row.takeTabRowField(nil, from: self); row.isHidden = true }
            return
        }
        row.onTabRowFieldChange = { [weak pane] in pane?.needsLayout = true }
        take = row.takeTabRowField(offer, from: self)
        if take == nil, !row.isHidden { onHideOwnRow?(row) }
        row.isHidden = take == nil
        guard let take else { return }
        let rowFrame = NSRect(x: frame.minX, y: frame.minY, width: take.lead + offer.tabInset, height: frame.height)
        if row.frame != rowFrame { row.frame = rowFrame }
    }

    /// From a field in the row `frame` of `pane` to the first tab: what shows before a field at the row's start. That
    /// is the strip's gap before its first tab (`inset`), less what a chrome line covers of the pane's leading edge
    /// (``PaneLeadingLineHosting``), on the display's pixels. Beside the sidebar's border the field showed 4.5 pt
    /// from the line and 5 pt from the first tab (Lucas 2026-12-05: "we need this to be pixel perfect").
    private static func gap(after frame: NSRect, in pane: NSView, inset: CGFloat) -> CGFloat {
        // In Shell and Connected Tab Sheet, give the inline compact omnibar clear breathing room before
        // the first tab (including the leading concave fillet width in Connected Tab Sheet).
        if CornerFlush.isShellActive {
            let layout = TabLayoutStyle.current
            return max(inset, layout.bezelInset + layout.feetRadius + Metrics.scale(3))
        }
        guard let window = pane.window, let host = sequence(first: pane.superview, next: { $0?.superview }).lazy.compactMap({ $0 as? any PaneLeadingLineHosting }).first else { return inset }
        let scale = max(window.backingScaleFactor, 1)
        let cover = (host.leadingLineCover(of: pane.convert(frame, to: nil)) * scale).rounded(.down) / scale
        return max(0, inset - cover)
    }

    /// Where a field in the row `frame` of `pane` starts: the strip's gap before its first tab, or after the window's
    /// traffic lights and titlebar accessory where they lie over the row (a pane at the window's top left with the
    /// sidebar hidden), as the strip's first tab does (`TabStripView.windowControlsInset`).
    private static func leading(of frame: NSRect, in pane: NSView, inset: CGFloat) -> CGFloat {
        // In Shell and Connected Tab Sheet, align the inline omnibar flush with the card's leading edge
        // (matching Tab 1 in Separate mode), while still clearing traffic lights when they overlap.
        let base = CornerFlush.isShellActive ? 0 : inset
        guard let window = pane.window else { return base }
        let row = pane.convert(frame, to: nil)
        var shown = CGRect.infinite
        var ancestor = pane.superview
        while let view = ancestor {
            shown = shown.intersection(view.convert(view.bounds, to: nil))
            ancestor = view.superview
        }
        guard let right = WindowTitlebar.windowControlsMaxX(over: row, shown: shown, lights: WindowTitlebar.trafficLightsFrame(in: window),
                                                            accessory: (window as? TitlebarAccessoryHosting)?.titlebarAccessoryFrame) else { return base }
        return max(base, ((right + Metrics.space3 - row.minX) * 2).rounded(.up) / 2)
    }
}

/// A view whose empty space belongs to the tab row while it lies under the row (a browser toolbar, past the tabs): a
/// press there moves the window and a right click opens the tab bar's menu, as on the strip's own empty space.
@MainActor public protocol PaneTabRowSpace: NSView {}
