public import AppKit

/// Minimal view surface needed by `HomeFilterPlaygroundSection` so `CmuxNextAgentLanes` does not
/// depend on `CmuxNextHome`.
@MainActor
public protocol HomeFilterPlaygroundView: NSView {
    var unreadOnly: Bool { get set }
    func filterPlaygroundParts() -> (toggle: CGRect, chip: CGRect?, emptyList: CGRect)
}
