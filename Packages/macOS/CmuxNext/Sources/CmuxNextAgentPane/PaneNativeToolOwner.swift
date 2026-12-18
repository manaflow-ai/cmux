import CmuxNextCompat
public import Foundation
public import Observation

/// Separates observable page ownership from AppKit's non-observable view hierarchy.
@MainActor @Observable
public final class PaneNativeToolOwner {
    public weak var model: AgentPaneModel?
    public init(model: AgentPaneModel? = nil) { self.model = model }

    /// The page-popup hooks of a pane's toolbar for the page this owner shows now (RFD 0207: a native button opens the
    /// page's own popup): open and close reach only that page, and the page's close notice goes to `closed`.
    public func popupHooks(closed: @escaping (String, String) -> Void) -> ((String, CGRect, [String]) -> Bool, (String) -> Void) {
        let model = self.model
        model?.tabRowPopups.closed = closed
        let open: (String, CGRect, [String]) -> Bool = { [weak model, weak self] id, rect, folded in
            guard let model, self?.model === model, model.tabRow.nativeToolsEnabled else { return false }
            return model.tabRowPopups.open?(id, rect, folded) ?? false
        }
        let close: (String) -> Void = { [weak model, weak self] id in
            guard let model, self?.model === model else { return }
            model.tabRowPopups.close?(id)
        }
        return (open, close)
    }
}
