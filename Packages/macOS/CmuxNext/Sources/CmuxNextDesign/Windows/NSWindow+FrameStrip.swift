#if DEBUG || CMUX_BENCH_HOOKS
public import AppKit
import Foundation

extension NSWindow {
    /// The report fields (Foundation values) of `frames` recorded from this window, the key sent at
    /// `sentAt` ms (`sentTime` in media time); nil when no frame came before the key.
    ///
    /// The analysis half of `debug.new_tab {action: "frame_strip"}` (DEBUG builds): the app sends the
    /// key or gesture and records the window (``WindowFrame``); this compares the frames and writes them.
    ///
    /// A paint-stable opening changes only the content area of the pane that shows the new page (its
    /// `contentHost`), and that in one step: every frame outside it equals the frame before the key or
    /// the last frame (`intermediate` counts the ones that equal neither), and no frame shows the content
    /// area blank, one flat color that was not there before the key (`blank`). PNGs of every frame and one
    /// strip (`strip.png`, the frames side by side) go to `dir`.
    ///
    /// In the content area `settled_ms` is the first frame equal to the last for good, `first_change_ms`
    /// the first unlike before the key, and `content_intermediate` counts frames equal to neither. The
    /// pane's strip (its tabs slide) is left out of those and of `intermediate`; `strip_intermediate`
    /// counts its frames equal to neither, and `desync` those where one of strip and content shows the
    /// new tab and the other the old one. Motion proof knobs and fields: ``MotionFrameProgress``.
    ///
    /// `panes`: every pane's content area at the key (`before`) and now (`final`), as ``frameStripUnitRects(of:)``
    /// gives them. A split, close or side panel moves panes other than the focused one, and any of them may show blank:
    /// each rect (both sets, deduplicated, at most 16) is judged like the content area in every frame, `blank_panes` a
    /// row's count of blank ones, and the row's `blank` is true when the content area or any pane is.
    public func frameStripReport(_ frames: [WindowFrame], sentAt: Double, sentTime: CFTimeInterval,
                                 content contentHost: NSView?, strip stripView: NSView?,
                                 panes: (before: [CGRect], final: [CGRect]) = ([], []), grid: Int = 1, tolerance: Double, jump: Double?,
                                 dir: String) async -> [String: Any]? {
        guard let first = frames.first, let last = frames.last, let before = frames.last(where: { $0.milliseconds < sentAt }) else { return nil }
        let content = contentHost.flatMap { pixelRect(of: $0, frame: first) }
        // The pane's strip, apart: its own motion (tabs sliding over) is not content.
        let strip = stripView.flatMap { $0.isHiddenOrHasHiddenAncestor ? nil : pixelRect(of: $0, frame: first) }
        func pixels(_ unit: CGRect) -> CGRect {
            CGRect(x: unit.minX * Double(first.width), y: unit.minY * Double(first.height),
                   width: unit.width * Double(first.width), height: unit.height * Double(first.height))
        }
        let paneRects = WindowFrame.paneRects(before: panes.before.map(pixels), final: panes.final.map(pixels), grid: grid)
        var rows: [[String: Any]] = []
        var intermediate = 0, blank = 0, blankPaneFrames = 0, contentIntermediate = 0, desync = 0, stripIntermediate = 0
        var settledAt: Double?, firstChange: Double?
        var progress = MotionFrameProgress(jump: jump)
        var writes: [(frame: WindowFrame, path: String)] = []
        let shown = frames.firstIndex { $0.milliseconds >= before.milliseconds } ?? frames.endIndex
        // Off the main actor: six comparisons a frame stalled it past the watchdog in a Debug build.
        let measures = await WindowFrame.measure(Array(frames[shown...]), before: before, last: last, content: content, strip: strip, panes: paneRects)
        for (offset, m) in measures.enumerated() {
            let index = shown + offset, frame = frames[index]
            let (insideBefore, insideFinal, stripBefore, stripFinal) = (m.insideBefore, m.insideFinal, m.stripBefore, m.stripFinal)
            let isIntermediate = m.outsideBefore > tolerance && m.outsideFinal > tolerance
            // One of the strip and the content at the new tab, the other still at the old one (L4).
            let isDesync = strip != nil
                && ((stripFinal <= tolerance && stripBefore > tolerance && insideBefore <= tolerance && insideFinal > tolerance)
                    || (insideFinal <= tolerance && insideBefore > tolerance && stripBefore <= tolerance && stripFinal > tolerance))
            // Neither the content before the key nor the settled one; blank: flat too (an empty terminal is flat).
            let isContentBlank = content != nil
                && WindowFrame.PaneMeasure.isBlank(flatness: m.flatness, vsBefore: insideBefore, vsFinal: insideFinal,
                                                   settledInk: m.settledInk, inkKept: m.inkKept, tolerance: tolerance)
            // Every pane's content area too: a split or close may blank a pane that is not the focused one.
            let blankPanes = m.panes.count(where: { $0.isBlank(tolerance: tolerance) })
            let isBlank = isContentBlank || blankPanes > 0
            if blankPanes > 0 { blankPaneFrames += 1 }
            let isContentIntermediate = frame.milliseconds > sentAt && insideBefore > tolerance && insideFinal > tolerance
            if isIntermediate { intermediate += 1 }
            progress.add(outsideBefore: m.outsideBefore, outsideFinal: m.outsideFinal)
            if isBlank { blank += 1 }
            if isContentIntermediate { contentIntermediate += 1 }
            if frame.milliseconds > sentAt {
                if stripBefore > tolerance && stripFinal > tolerance { stripIntermediate += 1 }
                if isDesync { desync += 1 }
                if firstChange == nil, insideBefore > tolerance { firstChange = frame.milliseconds - sentAt }
                if insideFinal > tolerance { settledAt = nil } else if settledAt == nil { settledAt = frame.milliseconds - sentAt }
            }
            let name = String(format: "frame-%03d.png", index)
            writes.append((frame, (dir as NSString).appendingPathComponent(name)))
            var row: [String: Any] = [
                "ms": (frame.milliseconds - sentAt).rounded(), "file": name,
                "outside_vs_before": m.outsideBefore, "outside_vs_final": m.outsideFinal, "intermediate": isIntermediate,
                "blank": isBlank, "blank_panes": Double(blankPanes), "content_blank": isContentBlank, "desync": isDesync, "content_intermediate": isContentIntermediate,
                // The content area's own differences, for a script's first-content and final-frame times.
                "content_vs_before": insideBefore, "content_vs_final": insideFinal, "flatness": m.flatness,
            ]
            // The pane's strip's own differences, for a script's frame of the new tab. Not in the row when no strip
            // is in view: a difference of 0 would say that the strip stayed the same.
            if strip != nil {
                row["strip_vs_before"] = stripBefore
                row["strip_vs_final"] = stripFinal
            }
            rows.append(row)
        }
        await WindowFrame.writeAll(writes, strip: frames.filter { $0.milliseconds >= before.milliseconds },
                                   stripPath: (dir as NSString).appendingPathComponent("strip.png"), in: dir)
        let motion = progress.fields(moving: intermediate, tabs: MotionTravelSummary("tabs.travel", after: sentTime))
        let report: [String: Any] = [
            "dir": dir, "frames": rows, "intermediate": Double(intermediate), "blank": Double(blank), "frame_count": Double(rows.count),
            "pane_rects": Double(paneRects.count), "blank_pane_frames": Double(blankPaneFrames),
            "content_intermediate": Double(contentIntermediate), "desync": Double(desync), "strip_intermediate": Double(stripIntermediate),
            "settled_ms": settledAt.map { $0.rounded() as Any } ?? NSNull(), "first_change_ms": firstChange.map { $0.rounded() as Any } ?? NSNull(),
            "mean_interval_ms": frames.count > 1 ? (last.milliseconds - first.milliseconds) / Double(frames.count - 1) : 0,
        ]
        return report.merging(motion.mapValues { $0 as Any }) { first, _ in first }
    }

    /// The window's rect in global display coordinates (top-left origin), for `WindowFrame.recordAbove`: a
    /// frame strip of what the screen shows there, the window's Chromium pages (child windows over it) too.
    public var frameStripBounds: CGRect? {
        guard let screen = NSScreen.screens.first else { return nil }
        return CGRect(x: frame.minX, y: screen.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
    }

    /// Each shown host's judged area (``NSView/frameStripJudgedArea(budget:)``: a browser's page, not its toolbar) as fractions of the window's captured image (top-left origin), at most 16: the `panes`
    /// of ``frameStripReport(_:sentAt:sentTime:content:strip:panes:tolerance:jump:dir:)``, read at the key and at the report.
    public func frameStripUnitRects(of hosts: [NSView]) -> [CGRect] {
        Array(hosts.lazy.filter { !$0.isHiddenOrHasHiddenAncestor }.compactMap { self.unitRect(of: $0.frameStripJudgedArea()) }.prefix(16))
    }

    /// `host`'s rect as fractions of the window's captured image (top-left origin), for `WindowFrame.record(crop:)`.
    public func unitRect(of host: NSView) -> CGRect? {
        guard host.window === self, frame.width > 0,
              let windowHeight = contentView?.superview?.bounds.height ?? contentView?.bounds.height, windowHeight > 0
        else { return nil }
        let rect = host.convert(host.bounds, to: nil)
        return CGRect(x: rect.minX / frame.width, y: (windowHeight - rect.maxY) / windowHeight, width: rect.width / frame.width, height: rect.height / windowHeight)
    }

    /// `host`'s bounds in `frame` pixels (top-left origin).
    private func pixelRect(of host: NSView, frame: WindowFrame) -> CGRect? {
        guard host.window === self,
              let windowHeight = contentView?.superview?.bounds.height ?? contentView?.bounds.height
        else { return nil }
        let rect = host.convert(host.bounds, to: nil)
        let sx = Double(frame.width) / self.frame.width, sy = Double(frame.height) / windowHeight
        return CGRect(x: rect.minX * sx, y: (windowHeight - rect.maxY) * sy, width: rect.width * sx, height: rect.height * sy)
    }
}
#endif
