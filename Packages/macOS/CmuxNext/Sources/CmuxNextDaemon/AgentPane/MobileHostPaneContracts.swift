/// Read-only view of this Mac's remembered New Tab picks (``NewTabChoiceMemory``), so `CmuxNextMobileHost`
/// does not import `CmuxNextAgentPane`.
@MainActor
public protocol NewTabChoiceMemoryReading: AnyObject {
    var agent: String? { get }
    var picks: AgentPaneLastPicks? { get }
    var startedProject: String? { get }
}

/// Narrow surface of ``AgentPaneStateLoss`` used by `CmuxNextMobileHost`'s paired-phones list.
public nonisolated protocol PairedQuitRecordChecking: AnyObject, Sendable {
    func lastQuitCutOffPairedPhones() -> Bool
    func pairedCutOffSettled()
}
