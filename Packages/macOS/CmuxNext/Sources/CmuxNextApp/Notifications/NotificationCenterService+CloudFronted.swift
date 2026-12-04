import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextTabs

/// Notifications of a Cloud chat this Mac's tab shows in place (``CloudFrontedChats``, cmux#47677).
///
/// The chat runs in its own workspace on the Cloud machine, which stays out of every window: its tab there is never
/// on screen, and its workspace has no sidebar row. Its daemon posts the chat's "finished" and "needs input" on that
/// tab, so the person saw no dot, no pane ring and no row dot, and the arrival's visibility, banner title and move to
/// the top all read a tab no one can see. Here the Mac tab that shows the chat takes the arrival: it is the tab the
/// person sees, in the workspace whose row they read. Kept unread, the Mac tab is marked unread (``TabUnreadMark``),
/// which draws its dot, its pane's ring and its workspace row's dot, and goes when the person views the tab. The
/// notification itself stays on the Cloud machine, read there when the chat is seen (acpmux's own read).
extension NotificationCenterService {
    /// The Mac tab that shows `tab` of Cloud machine `machine` in place, located in this Mac's store; nil for a tab
    /// no Mac tab fronts (a Cloud workspace a window shows, a terminal).
    func frontingMacTab(of tab: TabModel, onMachine machine: String) -> LocatedTab? {
        guard let services, !services.agentTabs.frontedChats.isEmpty,
              let mac = services.agentTabs.frontedChats.mac(showing: AgentTabKey(machine: machine, key: tab.id)),
              let store = services.machines.daemon(machine: mac.machine)?.store,
              let macTab = store.tab(id: mac.key) else { return nil }
        return locate(surface: macTab.surface, in: store)
    }

    /// The Cloud machine whose chat this Mac's tab `tab` shows in place; nil for any other tab.
    func frontedMachine(ofMacTab tab: String) -> String? {
        guard let services, !services.agentTabs.frontedChats.isEmpty else { return nil }
        return services.agentTabs.frontedChats.front(of: AgentTabKey(machine: services.machines.local.machineID, key: tab))?.machine
    }

    /// `notification` of Cloud machine `machine` arrives on `mac`, the Mac tab that shows its chat: read on sight
    /// there, or kept and marked unread (``markFrontedUnread``). `visibility` is the Mac tab's (tests pass their own).
    func arriveFronted(_ notification: DaemonNotification, mac: LocatedTab, machine: String, visibility: TerminalVisibility? = nil) {
        note("arrived \(notification.notification.rawValue) on \(machine): shown by \(mac.tab.id)")
        frontedArrival = mac.tab.id
        defer { frontedArrival = nil }
        arrive(notification, located: mac, visibility: visibility, machine: machine)
        // Acknowledged during the arrival (read on sight, typing, notifications off): nothing to mark.
        guard frontedArrival == mac.tab.id, !mac.tab.markedUnread else { return }
        note("mark \(mac.tab.id) unread for \(machine)")
        markFrontedUnread(mac.tab)
    }
}
