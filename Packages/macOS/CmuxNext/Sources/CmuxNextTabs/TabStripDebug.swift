public import AppKit

/// Benchmarks (`debug.hover_sweep`, R131): drive a strip's hover path
/// without a real pointer.
@MainActor
public struct TabStripDebug {
    public init() {}

    /// The center of the visible tab at `index` in `strip`'s coordinates.
    public static func tabCenter(in strip: TabStripView, at index: Int) -> CGPoint? {
        let tabs = strip.model.orderedTabs
        guard tabs.indices.contains(index), let cell = strip.cells[tabs[index].id] else { return nil }
        return strip.tabsClip.convert(CGPoint(x: cell.frame.midX, y: cell.frame.midY), to: strip)
    }

    /// The pointer moves to `point`, as a mouse move does.
    public static func pointerMoved(in strip: TabStripView, to point: CGPoint) { strip.updateHover(at: point, moved: true) }

    /// The image the strip's hover card shows now (nil: placeholder).
    public static func cardThumbnail(in strip: TabStripView) -> CGImage? { strip.hoverCard.shownThumbnail }

    /// `debug.motion` `trace_*` (a `MotionFrameTrace` sampler): each tab cell of a strip as
    /// `[id, x, width, opacity, iconOpacity, titleOpacity, titleX, titleEnd]` in the tab row (the last four: what
    /// the tab draws of its icon and its title on this frame, the title's left edge in the tab and where its clip
    /// ends there; `scripts/measure/tab-close-motion.py` checks a closing tab keeps both), the strip's width, and for a
    /// shown strip `plus: [x]` (its + in the tab row) and `strip_edges`: the strip in its window as
    /// `[minX, maxX, top, pillsMaxX]` (points, top-left origin; `pillsMaxX` the right edge of its last tab cell as
    /// shown), so a split's frames can be checked against the divider; nil for another view. A cell made since the
    /// last commit is on no frame yet and is left out (it has no presentation layer, and its model frame is its
    /// move's end: it read as one tick of a new tab at full width over its neighbour).
    public static func motionSample(_ view: NSView) -> [String: [Any]]? {
        guard let strip = view as? TabStripView else { return nil }
        // What shows on this frame: the presentation layer, with every Core Animation move in flight.
        var pills = -Double.infinity
        let committed = strip.tabsClip.layer?.presentation() != nil
        let tabs: [Any] = strip.cells.compactMap { id, cell -> [Any]? in
            guard let shown = cell.layer.presentation() ?? (committed ? nil : cell.layer) else { return nil }
            pills = max(pills, Double(strip.tabsClip.convert(CGPoint(x: shown.frame.maxX, y: 0), to: nil).x))
            let icon = cell.iconLayer.presentation() ?? cell.iconLayer
            let title = cell.titleLayer.presentation() ?? cell.titleLayer
            let clip = cell.titleLayer.mask.map { $0.presentation() ?? $0 }
            let titleEnd = title.frame.minX + min(title.bounds.width, clip?.frame.maxX ?? .infinity)
            return [id.rawValue, Double(shown.frame.minX), Double(shown.frame.width), Double(shown.opacity),
                    Double(icon.opacity), Double(title.opacity), Double(title.frame.minX), Double(titleEnd)] as [Any]
        }
        var sample: [String: [Any]] = ["tabs": tabs, "strip": [Double(strip.bounds.width)]]
        // Shown strips only: a hidden workspace's panes stay in the window.
        if let window = strip.window, !strip.isHiddenOrHasHiddenAncestor {
            let frame = strip.convert(strip.bounds, to: nil)
            let edges = [frame.minX, frame.maxX, window.frame.height - frame.maxY].map { (Double($0) * 100).rounded() / 100 }
            sample["strip_edges"] = [edges + [pills.isFinite ? (pills * 100).rounded() / 100 : 0]]
            if !strip.newTabButton.isHidden, let plus = strip.newTabButton.layer {
                sample["plus"] = [Double(strip.tabsClip.convert((plus.presentation() ?? plus).frame.origin, from: strip.contentView).x)]
            }
        }
        return sample
    }
}
