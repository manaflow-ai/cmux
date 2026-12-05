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
    /// With an explicit tab target the tab may be in any workspace; without
    /// one, the focused pane's selected tab (session-local browser tabs too).
    static func close(_ ctx: AppActionContext, _ invocation: ActionInvocation) {
        guard invocation.target?.kind == .tab || invocation["tab"]?.targetValue != nil else {
            // The burst bench's marks name the key event that ran this press (its press time).
            let trace = ctx.services.burstTrace
            let input = trace.isArmed ? ctx.registry.dispatchingInputEvent()?.timestamp ?? invocation.inputTimestamp : nil
            // Cmd-W while the focus a creation asked for is still on its way (Cmd-D, then Cmd-W at
            // once: its pane may have no controller yet, and the old pane still has the focus): the
            // creation it focuses closes, never the old pane's tab (CancelledCreation).
            if let content = ctx.focusedContent, case .tab(let id)? = content.focus.state.expectation?.key, content.daemon.cancelCreation(tab: id) {
                trace.mark(.creationCancelled, input: input)
                ctx.services.keyRouter.creationInputCoordinator.drop(tab: id, in: content.contentView.window); return content.showCancelledCreation()
            }
            // A press aimed at a pane the last close emptied (made before the frame showing the
            // focus elsewhere was presented, or a repeat of the held key that emptied it) closes
            // nothing, and says so (PaneCloseAim, Leo 2026-10-21, Lawrence 2026-10-23); the refusal
            // HUD marks it `refusal` for the burst bench.
            let press = TabCloseGuard.press(ctx, invocation)
            if invocation.origin == .user, let focus = ctx.focusedContent?.focus, focus.aimsAtEmptiedPane(press) {
                return ctx.refuse(RefusalStrings.closeAimedAtClosedPane)
            }
            guard let (pane, selected) = ctx.tab(invocation) else { return }
            defer { pane.workspace?.showCancelledCreation() } // a close of a pending split's stand-in: the focus to a live pane now
            // A Cmd-W while the last one's close still asks the daemon closes the next tab (TabCloseGuard).
            guard let id = invocation.origin == .user ? TabCloseGuard.cmdWTarget(selected, in: pane) : selected else { return }
            // The user's Cmd-W closes a pinned tab like any other, as Chrome's does (cmux-ad i8); the close
            // selects by the one close-selection rule (TabCloseSelection: its opener's family, else the next tab). Only Home's tab is kept.
            if invocation.origin == .user {
                // Several selected tabs close together (Chrome).
                if let selected = pane.stripModel.keyboardCloseSelection(id) {
                    let empties = TabCloseGuard.empties(pane, closing: selected)
                    if empties { pane.workspace?.focus.noteEmptied(pane.paneKey, by: press) }
                    trace.closed(tabs: selected.map(\.rawValue), emptiesPane: empties, input: input)
                    return CloseUndoToasts.close(in: pane, selected)
                }
                switch pane.stripModel.keyboardClose(id) {
                case .close: break
                case .select(let next): return pane.select(next)
                // Cmd-W in the Home Chief pane: nothing to close there, so no notice either.
                case .ignore: return
                }
            }
            let empties = TabCloseGuard.empties(pane, closing: [id])
            if invocation.origin == .user {
                if empties { pane.workspace?.focus.noteEmptied(pane.paneKey, by: press) }
                trace.closed(tabs: [id.rawValue], emptiesPane: empties, input: input)
            }
            // A link's tab outside the pane it was clicked in gives the focus back there, only as
            // its pane closes with it; while the pane has tabs, the focus stays (LinkOpener).
            let back = ctx.services.linkOpener.returnPane(closing: id, in: pane, emptiesPane: empties)
            // A user's Cmd-W gets an undo toast (REOPEN-CLOSED); automation does not.
            CloseUndoToasts.close(in: pane, [id])
            if let back, let content = back.workspace { PaneHandlers.focus(back.layoutPaneID, in: content) }
            return
        }
        guard let (tab, pane) = ctx.daemonTab(invocation) else { return }
        if let controller = ctx.services.paneController(for: pane) {
            return CloseUndoToasts.close(in: controller, ctx.actingTabs(invocation, controller, StripTabID(tab.id)))
        }
        let daemon = ctx.services.daemon(for: pane)
        if ProvisionalTab.isProvisional(surface: tab.surface) { _ = daemon.cancelCreation(tab: tab.id); return }
        let command = daemon.closeCommand(for: tab, closeSizing: LayoutSizingCoordinator.closePolicy(daemon: daemon, layoutModel: nil))
        if tab.kind == .remoteTerminal { ctx.services.remoteTerminals.viewClosed(tab) }
        ctx.send(command.label, command.run)
    }

    /// The explicitly targeted tab when no window shows it (rename and pin
    /// then go straight to the daemon; shown tabs use the strip's path).
    private static func hiddenTab(_ ctx: AppActionContext, _ invocation: ActionInvocation) -> TabModel? {
        guard invocation.target?.kind == .tab || invocation["tab"]?.targetValue != nil,
              let (tab, pane) = ctx.daemonTab(invocation), ctx.services.paneController(for: pane) == nil else { return nil }
        return tab
    }

    /// Renames a hidden targeted tab. Returns false when the tab is shown
    /// (or not targeted) and the caller should take the strip path.
    static func renameHidden(_ ctx: AppActionContext, _ invocation: ActionInvocation, name: String?) -> Bool {
        guard let tab = hiddenTab(ctx, invocation), let name else { return false }
        let surface = tab.surface
        ctx.send("rename-surface") { try await $0.renameTab(surface, to: name) }
        return true
    }
}
