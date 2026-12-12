#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
@testable import CmuxNextDesign
import Testing

/// `WindowDisplayPasses` (`debug.frames`' `window_displays_late`, `window_layouts_late`): a view that sets another
/// view's property in its `updateLayer()` has AppKit display the window a second time inside the transaction, and
/// one that asks for a layout there has it laid out again; one that touches its own layer only does neither. The
/// counter tells them apart and names the view and the one that wrote to it.
@MainActor @Suite(.serialized) struct WindowDisplayPassesTests {
    /// Paints its own layer in `updateLayer()`. With `paintsMark` it also sets the tint of the image view beside it,
    /// and with `asksLayout` it asks that view for a layout: the two mistakes the counter is for.
    private final class Painter: NSView {
        weak var mark: Mark?
        var paintsMark = false, asksLayout = false
        private(set) var paints = 0
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            paints += 1
            let ink: NSColor = paints.isMultiple(of: 2) ? .systemRed : .systemBlue
            layer?.backgroundColor = ink.cgColor
            if paintsMark { mark?.contentTintColor = ink }
            if asksLayout { mark?.needsLayout = true }
        }
    }

    private final class Mark: NSImageView {
        private(set) var layouts = 0
        override func layout() {
            layouts += 1
            super.layout()
        }
    }

    private final class Host: NSView {}

    private struct Bench {
        var window: NSWindow, painter: Painter, mark: Mark
    }

    private func make() -> Bench {
        _ = NSApplication.shared
        LayoutPassGuard.shared.install() // counts the window layout passes, and starts the display passes' count
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 120), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = Host(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        host.wantsLayer = true
        let painter = Painter(frame: NSRect(x: 10, y: 10, width: 80, height: 80))
        painter.wantsLayer = true
        let image = NSImage(size: NSSize(width: 16, height: 16), flipped: false) { rect in
            NSColor.black.setFill()
            rect.fill()
            return true
        }
        image.isTemplate = true
        let mark = Mark(frame: NSRect(x: 110, y: 10, width: 16, height: 16))
        mark.image = image
        mark.wantsLayer = true
        painter.mark = mark
        host.addSubview(painter)
        host.addSubview(mark)
        window.contentView = host
        window.orderFrontRegardless() // AppKit displays a window that is on screen
        return Bench(window: window, painter: painter, mark: mark)
    }

    private func display(_ layer: CALayer) {
        layer.displayIfNeeded()
        layer.sublayers?.forEach(display)
    }

    /// One transaction, to its end. A commit of this process displays its windows when AppKit's display cycle runs in
    /// it ("commit"). When it does not (a window that is on no screen), the same steps by hand in AppKit's order
    /// ("by hand"): the window's layout pass and its display pass, Core Animation's display of the layers, then the
    /// second run: the layout pass, and the display pass when a view asks for one.
    private func commit(_ window: NSWindow) -> String {
        let passes = LayoutPassGuard.shared.displayPasses.passes
        CATransaction.flush()
        guard LayoutPassGuard.shared.displayPasses.passes == passes else { return "commit" }
        window.layoutIfNeeded()
        window.displayIfNeeded()
        if let layer = window.contentView?.layer { display(layer) }
        window.layoutIfNeeded()
        if window.viewsNeedDisplay { window.displayIfNeeded() }
        CATransaction.flush()
        return "by hand"
    }

    /// Five repaints of the painter, one transaction each: the passes, the late ones, and how the transactions ran.
    private func repaints(_ bench: Bench) -> (passes: Int, late: Int, lateLayouts: Int, ran: String) {
        _ = commit(bench.window)
        let counts = LayoutPassGuard.shared.displayPasses
        let (passes, late, lateLayouts, paints) = (counts.passes, counts.late, counts.lateLayouts, bench.painter.paints)
        var ran: Set<String> = []
        for _ in 0..<5 {
            bench.painter.needsDisplay = true
            ran.insert(commit(bench.window))
        }
        #expect(bench.painter.paints - paints == 5, "the painter painted \(bench.painter.paints - paints) times in 5 transactions")
        return (counts.passes - passes, counts.late - late, counts.lateLayouts - lateLayouts, ran.sorted().joined(separator: ", "))
    }

    @Test func aViewThatPaintsItsOwnLayerIsDisplayedOnceATransaction() {
        let bench = make()
        defer { bench.window.close() }
        let seen = repaints(bench)
        print("WINDOW-DISPLAY-PASSES own layer only: \(seen.passes) passes, \(seen.late) late, \(seen.lateLayouts) late layouts in 5 transactions (\(seen.ran))")
        #expect(seen.passes >= 5, "5 repaints displayed the window \(seen.passes) times")
        #expect(seen.late == 0, "a view that painted its own layer only had the window displayed again \(seen.late) times")
        #expect(seen.lateLayouts == 0, "and laid out again \(seen.lateLayouts) times")
    }

    @Test func aViewThatPaintsAnotherViewInUpdateLayerIsCountedAndNamed() {
        let bench = make()
        defer {
            LayoutPassGuard.shared.displayPasses.namesLateViews = false
            bench.window.close()
        }
        bench.painter.paintsMark = true
        LayoutPassGuard.shared.displayPasses.namesLateViews = true
        let seen = repaints(bench)
        let named = LayoutPassGuard.shared.displayPasses.lateViews
        print("WINDOW-DISPLAY-PASSES another view's tint in updateLayer: \(seen.passes) passes, \(seen.late) late in 5 transactions (\(seen.ran)); named \(named)")
        #expect(seen.late >= 5, "5 repaints that each set another view's tint in updateLayer counted \(seen.late) late passes")
        #expect(named.contains { $0.key.contains("Mark") && $0.key.contains("Host") && $0.key.contains("(in Painter)") && $0.value > 0 },
                "the late passes named \(named)")
        // Off again: the names go, and the hooks with them; the count stays.
        LayoutPassGuard.shared.displayPasses.namesLateViews = false
        #expect(LayoutPassGuard.shared.displayPasses.lateViews.isEmpty)
        let after = repaints(bench)
        #expect(after.late >= 5 && LayoutPassGuard.shared.displayPasses.lateViews.isEmpty, "with names off: \(after.late) late, named \(LayoutPassGuard.shared.displayPasses.lateViews)")
    }

    @Test func aViewThatAsksForLayoutInUpdateLayerIsCountedAsALateLayout() {
        let bench = make()
        defer {
            LayoutPassGuard.shared.displayPasses.namesLateViews = false
            bench.window.close()
        }
        bench.painter.asksLayout = true
        LayoutPassGuard.shared.displayPasses.namesLateViews = true
        let layouts = bench.mark.layouts
        let seen = repaints(bench)
        let named = LayoutPassGuard.shared.displayPasses.lateViews
        print("WINDOW-DISPLAY-PASSES a layout asked for in updateLayer: \(seen.lateLayouts) late layouts, \(seen.late) late displays in 5 transactions "
            + "(\(seen.ran)); the view laid out \(bench.mark.layouts - layouts) times; named \(named)")
        #expect(bench.mark.layouts - layouts >= 5, "the view asked to lay out did so \(bench.mark.layouts - layouts) times")
        #expect(seen.lateLayouts >= 5, "5 repaints that each asked another view for layout in updateLayer counted \(seen.lateLayouts) late layouts")
        #expect(named.contains { $0.key.hasPrefix("layout: ") && $0.key.contains("Mark") && $0.value > 0 }, "the late layouts named \(named)")
    }

    @Test func debugFramesReportsThePassesPerFrame() {
        let bench = make()
        defer { bench.window.close() }
        _ = commit(bench.window)
        var counts = FrameLayoutCounts()
        counts.reset()
        counts.frame(records: false) // the probe's first tick records nothing
        bench.painter.needsDisplay = true
        _ = commit(bench.window)
        counts.frame(records: true)
        bench.painter.paintsMark = true
        bench.painter.needsDisplay = true
        _ = commit(bench.window)
        counts.frame(records: true)
        let report = counts.report(raw: true)
        let late = report["window_displays_late_per_frame"] as? [Int] ?? []
        #expect(late.count == 2 && late.first == 0 && (late.last ?? 0) >= 1, "late passes per frame: \(late)")
        #expect(report["window_displays_frames_2_plus"] as? Int == 1, "frames with a late pass: \(String(describing: report["window_displays_frames_2_plus"]))")
        #expect(report["window_late_frames"] as? Int == 1, "frames with a late pass of either kind: \(String(describing: report["window_late_frames"]))")
        #expect((report["window_displays"] as? Int ?? 0) >= 3, "display passes: \(String(describing: report["window_displays"]))")
        #expect(report["window_displays_late"] as? Int == late.reduce(0, +))
        #expect(report["window_layouts_late"] as? Int == 0, "late layouts: \(String(describing: report["window_layouts_late"]))")
        #expect(report["window_displays_late_views"] == nil, "names are off unless asked for")
    }
}
#endif
