public import AppKit
public import CmuxNextBrowser

/// RFD 0125 D7.5: a lease frame to the pane's marks. While an agent holds a tab's lease, the tab's chrome
/// shows the agent's ring, border and Stop as `marks` says (`browser.agents.driveIndicator`; nil is off);
/// Stop ends that lease (`stop`, which revokes the holder's live leases on the host).
extension BrowserHostProvider {
    /// The marks of `lease` on its tab, or nil (no lease, or the marks off).
    public static func agentDrive(of lease: ProviderLease?, marks: BrowserAgentDrive.Marks?, color: (String) -> CGColor) -> BrowserAgentDrive? {
        guard let lease, let marks else { return nil }
        let label = lease.label.isEmpty ? lease.actor : lease.label
        return BrowserAgentDrive(session: lease.session, label: label, color: NSColor(cgColor: color(lease.session)) ?? .controlAccentColor, marks: marks)
    }

    /// Shows `lease` on `state` (the tab `targetID`'s chrome state), with Stop wired to this provider.
    public func showAgentDrive(on state: BrowserChromeTabState?, targetID: String, lease: ProviderLease?,
                               marks: BrowserAgentDrive.Marks?, color: (String) -> CGColor) {
        guard let state else { return }
        state.onAgentStop = { [weak self] _ in _ = self?.requestLeaseAction(.stop, targetID: targetID) }
        state.agentDrive = Self.agentDrive(of: lease, marks: marks, color: color)
    }
}
