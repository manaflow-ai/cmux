import AppKit
import CmuxNextActions
import CmuxNextBrowser
import CmuxNextBrowserTabs

/// Page Info actions (the omnibar's "View site information" bubble). Each
/// handler runs the matching `PageInfoCommand` on the targeted page; the
/// bubble's own controls route through these (`installRouter`), so a click,
/// the palette, a context menu and `cmux browser page-info …` share one path.
enum PageInfoHandlers {
    static func bind(into registry: ActionRegistry, context: AppActionContext) {
        for id in PageInfoCommand.actionIDs {
            let actionID = ActionID(rawValue: id)
            // Disabled for the focused page (menu, palette, action.run), e.g.
            // Turn On Certificate Warnings Again where WebKit knows no Proceed.
            let reason: @MainActor (ActionInvocation) -> String? = { invocation in
                guard let entry = try? context.page(invocation), let chrome = entry.chrome,
                      let command = try? PageInfoCommand.from(actionID: id, arguments: [:]) else { return nil }
                return chrome.pageInfo.unavailableReason(for: command)
            }
            registry.bind(actionID, unavailable: { reason(ActionInvocation()) }, run: { invocation in
                let (_, chrome) = try context.shownPage(invocation)
                let arguments = invocation.arguments.compactMapValues(\.stringValue)
                do throws(PageInfoCommandError) {
                    try chrome.pageInfo.run(PageInfoCommand.from(actionID: id, arguments: arguments))
                } catch {
                    throw ActionFailure(message: error.message)
                }
            })
            // An explicit target (the bubble's own tab, a tab's context menu).
            ActionTargetReasons.set(actionID, in: registry, reason)
        }
    }

    /// Bubble controls run their registry action, targeted at the bubble's own tab (it may not be
    /// the focused pane's). Set on the chrome: the bubble is made when it first opens.
    static func installRouter(on entry: BrowserEntry, registry: ActionRegistry, services: AppServices) {
        let tabID = entry.key
        entry.state.pageInfoAgents = BrowserGrantRows(connection: { [weak services] in services?.daemon.connection },  // RFD 0125 D9
                                                      enabled: { [weak services] in services?.settings.map { SiteInfoAgentRowsSetting().value(in: $0.snapshot.root) } ?? false })
        entry.state.pageInfoCommandRouter = { [weak registry] command in
            guard let registry, let action = command.action else { return false }
            let invocation = ActionInvocation(
                target: ActionTargetRef(kind: .tab, id: tabID),
                arguments: action.arguments.mapValues { .string($0) }
            )
            return registry.perform(ActionID(rawValue: action.id), invocation: invocation)
        }
    }
}
