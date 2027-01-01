import CmuxNextActions
import CmuxNextDaemon
import CmuxNextSettings

/// Runs a cmux.json command action: types its command, then Return, into a new terminal tab in the targeted pane, or into
/// the targeted pane's selected terminal. A workspace target means its most recently focused pane, as for New Agent Chat.
enum ConfigCommandRunner {
    static func run(_ action: ConfigCommandAction, invocation asked: ActionInvocation, context: AppActionContext) {
        guard let invocation = asked.aimedAtPane({ AgentChatPlacement.resolve($0, services: context.services)?.pane.id })
        else { return context.refuse(RefusalStrings.noWorkspace(asked.target?.id ?? "")) }
        let text = action.command + "\r"
        switch action.target {
        case .newTabInCurrentPane:
            context.paneController(invocation)?.newTerminalTab(cwd: action.cwd, typing: text)
        case .currentTerminal:
            guard let (tab, _) = context.daemonTab(invocation) else { return }
            guard tab.kind == .pty else { return context.refuse(RefusalStrings.notATerminal) }
            context.send("config-action") { [surface = tab.surface] in try await $0.send(surface, text: text) }
        }
    }
}
