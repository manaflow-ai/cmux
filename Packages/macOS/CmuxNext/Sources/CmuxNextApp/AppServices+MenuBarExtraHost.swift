import AppKit
import CmuxNextActions
import CmuxNextAgentLanes
import CmuxNextMacScreen
import CmuxNextSettings

extension AppServices: MenuBarExtraHost {
    var menuBarAccount: MenuBarMenuState.Account? { SidebarAccount(cloud.auth)?.menuBarAccount(teamSymbol: TeamRowText.symbol(cloud.auth)) }
    var menuBarAvatar: NSImage? { SidebarAccount(cloud.auth)?.avatar.image(diameter: 16) }
    var menuBarSignInBackend: String? { cloud.configuration.backendLabel?.kind == "production" ? nil : cloud.configuration.signInBackendLine }
    var menuBarAgentsWorking: Int { AgentNeedsInputJump.workingCount(AgentNeedsInputJump.tabs(of: daemon.store)) }
    var menuBarAgentsNeedingInput: Int { AgentNeedsInputJump.targets(chats: .app, tabs: AgentNeedsInputJump.tabs(of: daemon.store)).count }
    var menuBarUpdateReady: Bool { updater.indicatorPhase.isReady }
    var menuBarShowsGlobalKey: Bool { settings?.snapshot.globalHotKey ?? CmuxConfigSnapshot.globalHotKeyDefault }

    var menuBarComputerUseAvailable: Bool { onboarding.computerUseSetup.phase == .ready }
    var menuBarComputerUseSessions: [MenuBarMenuState.ComputerUse.Session] { cmuxRemote.computerUse.menuBarSessions() }
    var menuBarUnread: [MenuBarMenuState.Chat] { AgentPriorityChats.app.menuBarChats(running: false, store: daemon.store) }
    var menuBarRunning: [MenuBarMenuState.Chat] { AgentPriorityChats.app.menuBarChats(running: true, store: daemon.store) }
    func menuBarChatImage(_ chat: MenuBarMenuState.Chat) -> NSImage? { AgentPriorityChats.menuBarImage(harness: chat.harness) }
    func menuBarResumeComputerUse(_ session: String) { cmuxRemote.sendComputerUseSession(.resume, session: session) }
    func menuBarShowComputerUseCursor(_ session: String) { cmuxRemote.sendComputerUseSession(.spotlight, session: session) }
    func menuBarExtensionRows() -> [NSView] { apps.client.statusItems.menuBarRows() }
    var menuBarIPhoneUse: [MenuBarIPhoneUse] {
        phones.iPhoneUse.activity.sorted { $0.value.lastAction > $1.value.lastAction }
            .map { MenuBarIPhoneUse(phoneID: $0.key.description, phoneName: $0.value.phoneName, agent: $0.value.agent.name) }
    }
    func menuBarOpenChat(_ id: String) { if let lane = AgentPriorityChats.app.lane(id) { SidebarPriorityFeed.open(lane, services: self) } }
}
