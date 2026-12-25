#if DEBUG
import AppKit
import CmuxNextWakeups

extension RemoteLayerPaneView {
    /// `debug.remote_layer {op: "ring", on}`: a 2-point cyan border on the pane's edge over the helper's picture, and
    /// red where the picture leaves the pane uncovered. Both change in the pane's own commits, so a recording of a
    /// resize shows, frame by frame, whether the helper's picture (the sample's `--resize-markers` edge) fits the pane.
    public func debugRing(_ on: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.borderColor = on ? CGColor(srgbRed: 0, green: 1, blue: 1, alpha: 1) : nil // colour-allow: a DEV measurement mark a recording's analysis looks for, not UI
        layer?.borderWidth = on ? 2 : 0
        layer?.backgroundColor = on ? CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1) : nil // colour-allow: a DEV measurement mark a recording's analysis looks for, not UI
        CATransaction.commit()
    }

    /// `debug.remote_layer {op: "sweep", seconds, period}`: resizes the pane's window on every display frame for
    /// `seconds`, its top-left corner fixed, between its size now and 55% of it, as a person dragging the window's
    /// corner does. Returns at once; the window is back at its size when the sweep ends.
    public func debugSweep(seconds: Double, period: Double) -> String? {
        guard let window else { return "the pane is not in a window" }
        // The sweep holds itself (its frame client's tick) until it ends.
        DebugWindowSweep(window: window, seconds: seconds, period: period).start(in: self)
        return nil
    }
}

/// Resizes one window on its display's frames (``RemoteLayerPaneView/debugSweep(seconds:period:)``), as a client of the
/// window's frame scheduler.
@MainActor
private final class DebugWindowSweep {
    private weak var window: NSWindow?
    private let base: NSRect
    private let seconds: Double
    private let period: Double
    private var frames: FrameClient?
    private var started: CFTimeInterval?

    init(window: NSWindow, seconds: Double, period: Double) {
        self.window = window
        base = window.frame
        self.seconds = seconds
        self.period = max(period, 0.2)
    }

    func start(in view: NSView) {
        // The client's closures hold the sweep while it ticks; the sweep lets the client go when it ends or its window
        // closes.
        let frames = FrameClient(owner: "debug.remote_layer.sweep", scheduler: { [weak view] in view.map(FrameScheduler.forView) ?? .app },
                                 dropped: { self.frames = nil }) { tick in self.step(at: tick.timestamp) }
        self.frames = frames
        frames.activate()
    }

    /// One frame of the sweep; false once it is over and the window is back at its size.
    private func step(at time: CFTimeInterval) -> Bool {
        let started = started ?? time
        self.started = started
        let elapsed = time - started
        guard let window, elapsed < seconds else {
            window?.setFrame(base, display: true)
            frames = nil
            return false
        }
        let wide = (sin(2 * .pi * elapsed / period) + 1) / 2, tall = (sin(2 * .pi * elapsed / (period * 1.37)) + 1) / 2
        let width = base.width * (0.55 + 0.45 * wide), height = base.height * (0.55 + 0.45 * tall)
        window.setFrame(NSRect(x: base.minX, y: base.maxY - height, width: width, height: height), display: true)
        return true
    }
}
#endif
