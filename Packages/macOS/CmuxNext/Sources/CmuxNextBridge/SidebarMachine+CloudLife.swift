public import CmuxNextSidebar

extension SidebarMachine {
    /// A Cloud Space machine's header: its life status word (`cloud.machine.watch`, `CloudSpaceMachine.status`) while
    /// the machine has no daemon to reach, else this header's link state; `problem` (a refused life step) is the tooltip.
    public func cloudLife(_ status: String, problem: String?) -> SidebarMachine {
        var header = self
        switch status {
        case "pausing": header.status = .pausing
        case "paused", "stopped": header.status = .paused
        case "deleting", "destroyed": header.status = .deleting
        default: break
        }
        if let problem { header.detail = problem }
        return header
    }
}
