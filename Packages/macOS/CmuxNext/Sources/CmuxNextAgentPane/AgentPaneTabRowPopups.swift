public import Foundation

/// The hooks between a native tab-row button and the page popup it opens (RFD 0207: the page draws what a native
/// button opens). Leo 2026-12-09: "can you have the swift buttons then the display is in react? the popover/react?"
@MainActor public final class AgentPaneTabRowPopups {
    /// Opens the page's popup for a tool at the button's frame in window coordinates, with the tools folded into it
    /// (the chat's "..."); false when the page cannot.
    public var open: ((String, CGRect, [String]) -> Bool)?
    /// Closes it (the same button pressed again).
    public var close: ((String) -> Void)?
    /// The page closed it, and why (`pane.tabRowTools.popupClosed`): the pane's toolbar unlights the button.
    public var closed: ((String, String) -> Void)?

    public init() {}

    /// The reasons a page may give for closing a popup.
    nonisolated static let reasons: Set<String> = ["escape", "pick", "outside", "replaced"]

    /// `pane.tabRowTools.popupClosed {id, reason}`, or nil when malformed.
    nonisolated static func request(_ params: [String: Any]?) -> AgentPaneRequest? {
        guard let id = params?["id"] as? String, !id.isEmpty, id.utf8.count <= AgentPaneTabRowTools.maximumTextBytes,
              let reason = params?["reason"] as? String, reasons.contains(reason) else { return nil }
        return .tabRowToolsPopupClosed(id: id, reason: reason)
    }
}
