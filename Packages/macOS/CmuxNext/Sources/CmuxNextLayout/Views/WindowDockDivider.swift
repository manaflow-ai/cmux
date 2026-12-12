public import AppKit
import CmuxNextDesign

/// The divider between workspaces belongs to the window host, outside either workspace's column layout.
@MainActor
public struct WindowDockDivider {
    public init() {}
    private static let identifier = NSUserInterfaceItemIdentifier("cmux.window.rightDock.divider")

    public static func remove(from host: NSView) {
        host.subviews.first { $0.identifier == identifier }?.removeFromSuperview()
    }

    public static func place(in host: NSView, dock: CGRect, gap: CGFloat, availableWidth: CGFloat,
                             resize: @escaping (Int) -> Void) {
        guard availableWidth > 0 else { return remove(from: host) }
        let handle: DividerHandleView
        if let existing = host.subviews.first(where: { $0.identifier == identifier }) as? DividerHandleView {
            handle = existing
        } else {
            handle = DividerHandleView(kind: .columnEdge(ColumnID("window.rightDock")), axis: .horizontal)
            handle.identifier = identifier
            handle.setAccessibilityIdentifier(identifier.rawValue)
            host.addSubview(handle)
        }
        // Workspace selection can mount a fresh content view above the handle.
        if host.subviews.last !== handle { host.addSubview(handle, positioned: .above, relativeTo: nil) }
        let band = max(gap, Metrics.dividerHitWidth)
        handle.frame = CGRect(x: dock.minX - (gap + band) / 2, y: dock.minY, width: band, height: dock.height)
        // Retain the press origin across relayouts until release. Window coordinates stay fixed as the handle moves.
        guard !handle.isDragging else { return }
        var press: CGFloat?
        var startWidth = dock.width
        var moved = false
        handle.onDrag = { [weak handle] event in
            func update(_ delta: CGFloat) {
                resize(Int(((startWidth + delta) / availableWidth * 1000).rounded()))
            }
            switch event {
            case let .began(point, _):
                guard let handle else { return }
                startWidth = dock.maxX - handle.frame.midX - gap / 2
                press = point.x
                moved = false
            case let .moved(point, _):
                moved = true
                if let press { update(press - point.x) }
            case let .ended(point, _):
                if moved, let press { update(press - point.x) }
            case .cancelled: if moved { update(0) }
            case .doubleClick: resize(WindowDocks.defaultExtentPermille)
            case .modifiersChanged: break
            }
        }
    }
}

extension WindowFrameGeometry.Placement {
    /// Place all workspace views and keep the right dock's divider aligned with their shared edge.
    @MainActor public func arrange(_ views: [String: NSView], stageID: String?, stageFrames: [(id: String, frame: CGRect)]?, host: NSView,
                        gap: CGFloat, availableWidth: CGFloat, resize: @escaping (String, Int) -> Void) {
        var frames = docks.map { (id: $0.workspace, frame: $0.frame) }
        if let stageFrames { frames += stageFrames }
        else if let stageID { frames.append((stageID, stage)) }
        for (id, frame) in frames {
            views[id]?.frame = CGRect(x: frame.minX, y: host.bounds.height - frame.maxY, width: frame.width, height: frame.height).integral
        }
        guard let right = docks.first(where: { $0.edge == .right && !$0.floating }), let dock = views[right.workspace]
        else { return WindowDockDivider.remove(from: host) }
        WindowDockDivider.place(in: host, dock: dock.frame, gap: gap, availableWidth: availableWidth) { resize(right.workspace, $0) }
    }
}
