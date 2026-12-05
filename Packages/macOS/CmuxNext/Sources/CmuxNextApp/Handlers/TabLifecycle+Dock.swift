import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextControl
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextSettings
import CmuxNextTabs
import CmuxNextWakeups
import CmuxNextWindowRules
import Foundation
import enum CmuxNextLayout.ChatColumnPlacement
import enum CmuxNextLayout.NewChatPlacement

extension TabLifecycle {
    /// Tools opened by a person from the chat dock are placed before Auto Layout: its strip is
    /// the right column, regardless of which strip pane was focused last or the tiling setting.
    /// The working directory comes from the chat, never from the terminal above the new split.
    static func openTerminalFromDock(_ ctx: AppActionContext, _ invocation: ActionInvocation, pane: PaneModel,
                                     cwd: String?, keep: Bool?, cloud: CloudTool? = nil) -> Bool {
        guard invocation.origin == .user, !invocation.besideCaller,
              let chat = ctx.services.paneController(for: pane) else { return false }
        let start = cwd ?? NewTerminalStart.uninherited(.tab, services: ctx.services, daemon: chat.daemon, besides: chat.selectedTab)
            ?? NewTerminalStart.inherited(besides: chat.selectedTab, in: pane, services: ctx.services)
        return ChatColumnPlacement.openTool(from: chat, services: ctx.services, kind: .terminal) { target, placed in
            guard target.daemon.connection != nil else { return false }
            let then = placed ?? NewTabSlot.placing(after: target.selectedTab, services: ctx.services, then: nil)
            if let cloud { return cloud.openTerminal(in: target.pane, placed: then, placementOwner: placed != nil, services: ctx.services) }
            target.newTerminalTab(cwd: start, keep: keep, daemonResolvesCwd: true, placementOwner: placed != nil, then: then)
            return true
        }
    }

    /// A browser uses the same serialized right-column open as a terminal. Preserve the requested
    /// profile; while a split is being made, its upper pane keeps
    /// showing its existing tab and the browser appears only after its move below lands.
    static func openBrowserFromDock(_ ctx: AppActionContext, _ invocation: ActionInvocation, pane: PaneModel,
                                    url: URL?, engine: String?, profile: AgentBrowserProfile.Request, cloud: CloudTool? = nil) -> Bool {
        guard invocation.origin == .user, !invocation.besideCaller,
              let chat = ctx.services.paneController(for: pane) else { return false }
        if let cloud {
            // The dock's right column, as below, once the machine's page is made.
            guard case .tab = ChatColumnPlacement.resolve(from: chat, services: ctx.services) else { return false }
            return cloud.openBrowser(url: url, in: chat.pane, from: chat, services: ctx.services) { [weak chat] adopt in
                guard let chat else { return false }
                return ChatColumnPlacement.openTool(from: chat, services: ctx.services, background: invocation.opensInBackground, kind: .browser) { target, placed in
                    adopt(target, placed != nil || invocation.opensInBackground, placed != nil,
                          placed ?? NewTabSlot.placing(after: target.selectedTab, services: ctx.services, then: nil), nil)
                }
            }
        }
        return ChatColumnPlacement.openTool(from: chat, services: ctx.services, background: invocation.opensInBackground, kind: .browser) { target, placed in
            let then = placed ?? NewTabSlot.placing(after: target.selectedTab, services: ctx.services, then: nil)
            let background = placed != nil || invocation.opensInBackground
            switch profile {
            case .cascade:
                // No URL given: a blank tab, as from any other pane (#37384).
                return target.newBrowserTab(url: url, engine: engine, background: background, placementOwner: placed != nil, then: then)
            case .explicit(let id):
                return target.newBrowserTab(url: url, engine: engine, background: background, profile: id, placementOwner: placed != nil, then: then)
            case .agent:
                let profiles = ctx.services.browserProfiles
                ctx.registry.track(Task { @MainActor in
                    do {
                        let id = try await AgentBrowserProfile.ensure(profiles)
                        target.newBrowserTab(url: url, engine: engine, background: background, profile: id, placementOwner: placed != nil, then: then)
                        return nil
                    } catch {
                        return "agent-browser-profile: \(error)"
                    }
                })
                return true
            }
        }
    }
}
