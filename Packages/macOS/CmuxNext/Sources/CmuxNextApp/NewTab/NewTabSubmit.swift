import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextNewTab
import CmuxNextSettings
import Foundation
import enum CmuxNextLayout.ChatColumnPlacement

extension NewTabPage {
    /// The address a browser pick of the page goes to: a search, a cmux/Chromium page, or the typed
    /// destination (typos fixed).
    static func browserURL(_ request: AgentPaneOpenTab, services: AppServices) -> URL? {
        NewTabSubmit.browserURL(request, resolver: services.cache.suggestionEngine.resolver)
    }
}

typealias NewTabSubmit = CmuxNextNewTab.NewTabSubmit

extension NewTabSubmit {
    /// Runs the action in the invocation's pane.
    @MainActor
    static func run(_ invocation: ActionInvocation, _ ctx: AppActionContext) {
        guard let pane = ctx.paneController(invocation) else { return }
        let services = ctx.services
        guard let plan = plan(invocation, resolver: services.cache.suggestionEngine.resolver,
                              registry: services.registry, linkScheme: services.linkScheme) else { return }
        let cwd = pane.selectedTab?.cwd
        switch plan {
        case .page:
            pane.newTabPage(reusingShown: true)
        case .refused(let reason):
            services.registry.refuse(reason)
        case .terminal(let command):
            // From the chat dock, the main pane, the terminal opens in the strip beside it (Leo 2026-10-30: "not to
            // open it up in the main pane"); a browser does through openBrowser's own route. Review
            // of #28544 at 39fa77d8: `!ls` typed on the native page as a prompt made its terminal in the dock.
            // Only a person's submission moves: a script's (CLI, MCP) aimed at the dock opens where it asked, as in
            // TabLifecycle (delta review of #28544 at 54e3d1bf).
            let chatPlacement = ChatColumnPlacement.keepsNewTabPage(in: pane) || NewTabPage.docksChat(pane)
            guard plan.opensBesideChat(origin: invocation.origin) && chatPlacement else {
                pane.newTerminalTab(cwd: cwd, typing: command.isEmpty ? nil : command)
                return
            }
            services.linkOpener.open(from: pane, kind: .terminal, opening: .tool) { target, placed in
                target.newTerminalTab(cwd: cwd, typing: command.isEmpty ? nil : command, placementOwner: placed != nil) { surface in placed?(surface) }
                return true
            }
        case .browser(let url):
            if invocation.origin == .user, ChatColumnPlacement.isBelowChat(pane) { _ = pane.newBrowserTab(url: url, engine: BrowserEngineTag.engine(for: url)); return }
            guard let open = browserInvocation(url, from: invocation) else { return }
            TabLifecycle.newBrowser(ctx, open)
        case .chat(let prompt, let harness):
            // The prompt goes out by itself only when a person typed it here (palette, menu);
            // a CLI, MCP or script prompt waits in the composer for a Send (cx-k21v gap 4).
            let seed = AgentPaneSeedSource(AgentPaneSeed(cwd: cwd, prompt: prompt,
                                                         promptBy: invocation.origin == .user ? .person : .automation,
                                                         harness: harness))
            pane.openAgentTab(seed: seed)
        }
    }
}
