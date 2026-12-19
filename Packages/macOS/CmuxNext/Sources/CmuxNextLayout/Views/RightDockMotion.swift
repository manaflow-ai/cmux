public import AppKit
public import CmuxNextDesign

/// The model changes immediately. Only the window's presentation keeps a closing Dock mounted.
@MainActor
public final class RightDockMotion {
    public init() {}
    private var previous: WindowDocks.Dock?
    private var fraction: CGFloat = 0
    private var start: CGFloat = 0
    private var target: CGFloat = 0
    private weak var host: MainPaneCardView?
    public private(set) lazy var animation = TimedProgress { [weak self] progress in
        guard let self, let host = self.host else { return }
        fraction = start + (target - start) * CGFloat(progress)
        host.arrangeContent?(host.bounds)
    }

    public func reset() {
        animation.stop()
        previous = nil
        fraction = 0
    }

    public func update(_ docks: inout WindowDocks, creating: String?, in host: MainPaneCardView, settled: @escaping @MainActor () -> Void) {
        guard let dock = docks.dock(at: .right) else { return reset() }
        defer { previous = dock }
        let end: CGFloat = dock.hidden ? 0 : 1
        let same = previous?.workspace == dock.workspace
        if !same || previous?.hidden != dock.hidden {
            animation.stop()
            if !same { fraction = 0 }
            let duration = Motion.sidebar.duration(dock.hidden ? .disappear : .appear, in: host.window)
            // Restores, replacements and moves land directly. A newly created Dock sidebar slides in.
            guard (same || creating == dock.workspace), fraction != end,
                  duration > 0, Motion.sidebar.canAnimate(in: host) else {
                fraction = end
                return
            }
            self.host = host
            start = fraction
            target = end
            animation.activeCurve = dock.mode == .overlay ? TimedProgress.drawerCurve : TimedProgress.curve
            animation.run(duration: duration, in: host, trace: "dock.right", completion: settled)
        }
        if animation.isRunning { _ = docks.reveal(dock.workspace) }
    }

    /// Translate the full-width Dock. Interpolate the remaining edges between the two actual
    /// layouts, including the opposite dock's width cap and the top and bottom corner owners.
    public func placement(_ docks: WindowDocks, geometry: WindowFrameGeometry, in area: CGRect) -> WindowFrameGeometry.Placement {
        var shown = geometry.place(docks, in: area)
        guard animation.isRunning, fraction < 1 else { return shown }
        var closed = docks
        _ = closed.toggle(.right)
        let hidden = geometry.place(closed, in: area)
        func blend(_ from: CGRect, _ to: CGRect) -> CGRect {
            let left = (from.minX + (to.minX - from.minX) * fraction).rounded()
            let right = (from.maxX + (to.maxX - from.maxX) * fraction).rounded()
            return CGRect(x: left, y: to.minY, width: right - left, height: to.height)
        }
        shown.stage = blend(hidden.stage, shown.stage)
        for index in shown.docks.indices {
            let dock = shown.docks[index]
            let from = hidden.frame(of: dock.workspace) ?? dock.frame.offsetBy(dx: dock.frame.width + geometry.gap, dy: 0)
            shown.docks[index].frame = blend(from, dock.frame)
        }
        return shown
    }
}
