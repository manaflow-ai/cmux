import AppKit

/// A window that runs a block after its current layout pass (the app's shell window): a view that must ask an ancestor
/// for another layout from inside its own `layout()` hands the block over instead of running it in the pass.
@MainActor
public protocol AfterLayoutPassScheduling: AnyObject {
    func afterLayoutPass(_ block: @escaping () -> Void)
}

/// One that painted and is shown again waits for its frame at the size it
/// shows at (`AgentPageRedraw`, a moved Chromium page: `AgentPaneView.movedPageWaits`).
/// In the view's own module, so every ``PanePaintHold`` sees it: in the app target only, a hold begun by this package's
/// code paths or tests found no gate on the pane and did nothing.
extension AgentPaneView: PaneFirstPaintGated {
    public var awaitsFirstPaint: Bool { !(model.hasPainted || (model.newTab != nil && model.hasBootPainted)) || redraw.awaits(self) || movedPageWaits }

    public func whenFirstPainted(_ body: @escaping () -> Void) {
        if owesThemeFrame {
            return model.newTabOwedFrame.onThemePaid.append { [weak self] in
                if let self { whenFirstPainted(body) } else { body() }
            }
        }
        guard model.hasPainted || (model.newTab != nil && model.hasBootPainted) else { return (model.newTab != nil ? model.whenBootOrPainted : model.whenPainted)(body) }
        // It may answer from this view's own layout(): the hold ends once the window's pass is done.
        whenDrawnAtItsSize { [weak self] in
            if let window = self?.window as? any AfterLayoutPassScheduling { window.afterLayoutPass(body) } else { body() }
        }
    }
}
