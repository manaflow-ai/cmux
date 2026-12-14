public import AppKit
public import CmuxNextDesign

// Pane chrome measurement (`debug.pane_chrome`, tests).
extension TabStripView {
    /// The first (leftmost) tab's pill in this view's coordinates (flipped,
    /// top-left origin), or nil with no tab.
    public var firstTabPillFrame: CGRect? {
        guard let cell = cells.values.filter({ $0.frame.width > 0.5 }).min(by: { $0.frame.minX < $1.frame.minX }) else { return nil }
        let pill = cell.pillFrameInCell
        let origin = tabsClip.convert(CGPoint(x: cell.frame.minX + pill.minX, y: cell.frame.minY + pill.minY), to: self)
        return CGRect(origin: origin, size: pill.size)
    }

    /// Every laid-out tab's [x, width] in strip content points, in order
    /// (members collapsed behind a group chip and the drop gap left out).
    public var tabSlots: [[Double]] {
        result.slots.filter { !$0.isCollapsed && $0.id != Self.placeholderID }.map { [Double($0.x), Double($0.width)] }
    }

    /// The width the tabs may fill.
    public var tabAvailableWidth: Double { Double(result.availableWidth) }

    /// The empty strip space a press there treats as empty (`titlebarHit` `.empty`: where a pane drag starts), in
    /// this view's coordinates: from the end of the tabs, chips and + buttons to the strip's trailing edge; nil when
    /// the run fills the strip. The split-move bench presses here (scripts/cmux-next/split-scale-bench.py).
    public var emptyStripSpace: CGRect? {
        let start = mouseRects().map(\.maxX).max() ?? 0
        guard bounds.maxX - start > 0.5 else { return nil }
        return CGRect(x: start, y: bounds.minY, width: bounds.maxX - start, height: bounds.height)
    }

    /// The narrowest strip at which no tab shrinks: its end gaps, the window controls it keeps clear of, the pinned tabs,
    /// chips and every other tab at its full width, the + controls, and the titlebar's trailing drag room. A row gives its accessories only what is past
    /// this (``TabRowAccessoryFit``, #53314); infinite for a tab that fills the strip (Full Width Tab).
    public var naturalWidth: CGFloat {
        if case .fullWidth = result.share { return .infinity }
        let scale = window?.backingScaleFactor ?? 2
        let edges = PaneEdgeLineCover.stripEdges(for: self, isPaneTabRow: isPaneTabRow, endGap: metrics.endGap(scale: scale), scale: scale)
        let share = TabLayoutEngine.rowShare(count: result.flexibleCount, available: .greatestFiniteMagnitude, style: model.style, metrics: metrics)
        let tabs = (0..<result.flexibleCount).reduce(result.reservedWidth) { $0 + share.width(at: $1) }
        return edges.leading + edges.trailing + titlebarTrailingRoom + windowControlsInset + tabs + (model.showsNewTabButton ? newTabLeadingGap + newTabControlsWidth : 0)
    }

    /// The narrowest strip at which its first ``readableTabCount`` unpinned tabs still read a title
    /// (``readableTabWidth``, or their full width when that is less): the pane's toolbar folds its buttons into the
    /// chat's "..." before it takes the tabs below this (Leo 2026-12-14, tabs cut to "Kun" and "Bisc" beside a full row
    /// of icons: "what if we had the terminal/browser icon, maybe even session info, gradually shrink into the
    /// ellipsis at narrower widths?"). It reads the model's tabs and the metrics, never a layout (a strip not yet laid
    /// out has no layout result), so the toolbar it caps cannot move it.
    public var readableFloor: CGFloat {
        let scale = window?.backingScaleFactor ?? 2
        let edges = PaneEdgeLineCover.stripEdges(for: self, isPaneTabRow: isPaneTabRow, endGap: metrics.endGap(scale: scale), scale: scale)
        let unpinned = model.tabs.filter { !$0.isPinned }.count, pinned = model.tabs.count - unpinned
        let tabs = CGFloat(pinned) * metrics.pinnedTabWidth
            + CGFloat(min(unpinned, Self.readableTabCount)) * min(metrics.maxTabWidth, Self.readableTabWidth)
        return edges.leading + edges.trailing + titlebarTrailingRoom + windowControlsInset + tabs
            + (model.showsNewTabButton ? newTabLeadingGap + newTabControlsWidth : 0)
    }

    /// A tab wide enough for its icon and about ten characters of title.
    public static let readableTabWidth: CGFloat = 112
    /// The tabs ``readableFloor`` keeps readable; more share the strip as before (they shrink, then scroll).
    public static let readableTabCount = 3

    /// Lays the superview (the pane) out again when the layout just made changed ``naturalWidth`` (a tab opened or
    /// closed, a group collapsed, Full Width Tab): the room a chat's summary gets in the row follows it (#53314). Only
    /// then, never on a title or a badge.
    func noteNaturalWidth() {
        let width = naturalWidth
        guard width != reportedNaturalWidth else { return }
        reportedNaturalWidth = width
        superview?.needsLayout = true
    }
}

// `debug.top_alignment`: the strip and its first pill (the topmost strip is the top row's).
extension TabStripView: TopAlignmentReporting {
    public var topAlignmentKind: String { "strip" }

    public func topAlignmentFrames() -> [String: CGRect] {
        firstTabPillFrame.map { ["pill": $0] } ?? [:]
    }
}
