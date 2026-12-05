public import AppKit

/// A window that runs a block after its current layout pass, or at once when no pass runs (the app's shell window):
/// for a view that must ask an ancestor for another layout from inside its own `layout()`.
@MainActor
public protocol LayoutPassDeferring: AnyObject {
    func afterLayoutPass(_ block: @escaping () -> Void)
}

/// One that painted and is shown again waits for its frame at the size it
/// shows at (`AgentPageRedraw`, a moved Chromium page: `AgentPaneView.movedPageWaits`).
///
/// The conformance lives with the view and the protocol, not in the app module: each test target now runs as its own
/// bundle with only its own dependencies linked (Xcode 27's package builds), so a conformance in `CmuxNextApp` was
/// missing from `CmuxNextAgentPaneTests`. There `PanePaintHold.begin` found no `PaneFirstPaintGated` page and held
/// nothing (`AgentPaneChromiumVisibilityTests`).
extension AgentPaneView: PaneFirstPaintGated {
    public var awaitsFirstPaint: Bool { !model.hasPainted || redraw.awaits(self) || movedPageWaits }

    public func whenFirstPainted(_ body: @escaping () -> Void) {
        guard model.hasPainted else { return model.whenPainted(body) }
        // It may answer from this view's own layout(): the hold ends once the window's pass is done.
        whenDrawnAtItsSize { [weak self] in
            if let window = self?.window as? any LayoutPassDeferring { window.afterLayoutPass(body) } else { body() }
        }
    }
}
