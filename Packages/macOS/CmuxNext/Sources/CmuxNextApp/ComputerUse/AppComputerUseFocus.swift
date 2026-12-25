import AppKit
import CmuxNextAgentPane
import CmuxNextComputerUse; import CmuxNextComputerUsePreview
import CmuxNextDaemon

/// The App's ``ComputerUseFocusing`` (target app by pid, calling terminal via tab reveal) and chat preview bridge.
@MainActor final class AppComputerUseFocus: ComputerUseFocusing {
    static func showPreview(_ card: ComputerUseChatPreview?, on view: AgentPaneView, onAction: @escaping @MainActor (String, ComputerUseChatPreview.Action) -> Void) {
        let mapped = card.map { c in AgentPaneComputerUsePreview(session: c.session, app: c.app, done: c.done, frame: c.frame, pointer: c.pointer.map { .init(x: $0.x, y: $0.y, click: $0.click, windowWidth: $0.windowWidth) }, place: c.place.map { .init(x: $0.x, y: $0.y, size: .init(rawValue: $0.size.rawValue) ?? .small) }, hidden: c.hidden) }
        AgentPaneComputerUsePreview.show(mapped, on: view) { session, action in switch action { case .open: onAction(session, .open); case .close: onAction(session, .close); case .show: onAction(session, .show); case .place(let m): onAction(session, .place(.init(x: m.x, y: m.y, size: m.size.flatMap { .init(rawValue: $0.rawValue) }))) } }
    }
    private weak var services: AppServices?

    init(services: AppServices) { self.services = services }
    func raiseTarget(of session: ComputerUseLiveSession) -> Bool {
        guard let target = session.target else { return false }
        // The host reports the pid it acted on; a recycled pid of another app is refused by the bundle id.
        guard let pid = target.pid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated,
              target.bundleID == nil || app.bundleIdentifier == target.bundleID else { return false }
        return app.activate(options: [])
    }

    func revealCallingTerminal(of session: ComputerUseLiveSession) -> Bool {
        guard let services else { return false }
        // No terminal: an agent chat's session, shown by its chat tab (`.focus` activates cmux).
        guard let terminal = session.terminalID else { return services.agentTabs.tab(showing: session.id).map { services.revealTab($0, intent: .focus) } ?? false }
        for daemon in services.machines.daemons {
            if let tab = daemon.store.tab(terminal: TerminalID(rawValue: terminal)) ?? daemon.store.tab(terminalResource: ResourceID(rawValue: terminal)) { return services.revealTab(tab.id, intent: .focus) }
        }
        return false
    }
}
