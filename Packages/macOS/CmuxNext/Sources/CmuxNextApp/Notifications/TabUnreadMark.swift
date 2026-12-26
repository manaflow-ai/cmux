import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextNotifications

typealias TabUnreadMark = CmuxNextNotifications.TabUnreadMark

@MainActor
extension CmuxNextNotifications.TabUnreadMark {
    /// Toggles `tab` on its owning daemon (`Option-Command-U`, palette Mark Tab Unread, and tab menu).
    static func toggle(_ tab: TabModel, pane: PaneModel, context: AppActionContext) throws {
        let daemon = context.services.daemon(for: pane), notifications = context.services.notifications
        try toggle(
            tab, daemon: daemon, hasFinishedRing: hasAgentFinishedRing(tab, on: daemon, notifications),
            clearAgentFinished: {
                guard notifications.agentFinished[tab.id] != nil else { return }
                notifications.agentFinished[tab.id] = nil
                notifications.quietAgentFinishes.remove(tab.id)
            },
            acknowledge: { notifications.acknowledge(tab, owner: daemon) },
            noteMarkedWhileViewed: { noteMarkedWhileViewed(tab, in: pane, on: daemon, notifications) })
    }

    /// Whether `tab` draws the opt-in local agent turn-end ring now (none while its chat runs a turn).
    private static func hasAgentFinishedRing(_ tab: TabModel, on daemon: DaemonService, _ notifications: NotificationCenterService) -> Bool {
        guard daemon.isLocal, let chat = tab.agentSession, DesignSettings.shared.attention.rings(agentChat: true),
              notifications.agentFinished[tab.id] != nil else { return false }
        let machines = notifications.services?.machines
        return !AgentTurnStateStore.shared.runsTurn(chat, isChatMachine: { machines?.machineID(peer: $0) == MachineRegistry.localID })
    }

    /// Records `tab` as already looked at when it is marked unread while it shows in the active window's focused pane
    /// (also behind a transient overlay or right after launch), so the mark stays until the person comes back to it.
    private static func noteMarkedWhileViewed(_ tab: TabModel, in pane: PaneModel, on daemon: DaemonService,
                                              _ notifications: NotificationCenterService) {
        let active = notifications.services?.windows.active
        let isFocused = active?.content?.daemon === daemon && active?.focusedPane?.pane === pane
            && active?.focusedPane?.stripModel.selectedID?.rawValue == tab.id
        if notifications.isViewed(tab) || isFocused { notifications.viewedTabMarks.noteViewed(notifications.highlightKey(for: tab)) }
    }
}
