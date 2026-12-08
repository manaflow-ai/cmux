import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextWindowRules
import enum CmuxNextLayout.ChatColumnPlacement

// Tab moves out of the pane (split, column, workspace, window), unread
// state, per-kind tab verbs, and identifier copies (links: LinkHandlers).
extension TabHandlers {
    static func bindMoreActions(into registry: ActionRegistry, context ctx: AppActionContext) {
        bindLayoutMoves(registry, ctx)
        bindTabState(registry, ctx)
        bindIdentifiers(into: registry, context: ctx)
    }

    private static func bindLayoutMoves(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        registry.bind("tab.moveToNewSplit", invoke: { invocation in
            guard let (tab, pane) = ctx.daemonTab(invocation) else { return }
            let keepFocus = invocation["keepFocus"]?.boolValue == true
            // The chat dock never splits (ChatDockRules): a chat moved out of it to its right, when the
            // dock keeps another tab, gets a new column right after the dock, so a docked chat's
            // subagents open beside it. Every other split of the dock is refused, a lone docked chat's
            // too (the dock would close). The decision is Rust's (cmux-window-rules `tabs::move_to_split`).
            let dock = ctx.services.columnHandle(containing: pane)
            let facts = WindowRules.MoveToSplitFacts(direction: invocation["direction"]?.stringValue, group: false, tabsInPane: pane.tabs.count,
                                                     chatDock: ChatDockRules.isChatDock(pane, services: ctx.services),
                                                     chat: ChatColumnPlacement.isChat(tab, services: ctx.services), dockColumn: dock != nil)
            guard let move = WindowRules().moveToSplit(facts), move.decision != "refuse" else { return ctx.refuse(RefusalStrings.chatDockCannotSplit) }
            let edge = move.edge.flatMap(PaneEdge.init(rawValue:)) ?? .right
            if move.decision == "columnAfterDock", let dock {
                let reveal = revealer(ctx, tab: tab, outcome: .newColumn(screenID: "", afterColumnID: ""), workspaceID: nil)
                return TabMoves.toNewColumn(tab, anchor: pane, afterColumn: dock, services: ctx.services, keepFocus: keepFocus) { ok in
                    if !ok { ctx.services.restoreDetachedTab(tab.id) }
                    reveal(ok)
                }
            }
            let reveal = revealer(ctx, tab: tab, outcome: .newSplit(paneID: pane.id, edge: .right), workspaceID: nil)
            TabMoves.toNewSplit(tab, pane: pane, edge: edge, services: ctx.services, keepFocus: keepFocus) { ok in
                if !ok { ctx.services.restoreDetachedTab(tab.id) }
                reveal(ok)
            }
        })
        registry.bind("tab.moveToNewColumn", invoke: { invocation in
            guard let (tab, pane) = ctx.daemonTab(invocation) else { return }
            let reveal = revealer(ctx, tab: tab, outcome: .newColumn(screenID: "", afterColumnID: ""), workspaceID: nil)
            TabMoves.toNewColumn(tab, anchor: pane, services: ctx.services, keepFocus: invocation["keepFocus"]?.boolValue == true, completion: reveal)
        })
        registry.bind("tab.moveToWorkspace", invoke: { invocation in
            guard let (tab, _) = ctx.daemonTab(invocation), let workspace = ctx.workspaceArgument(invocation) else { return }
            let reveal = revealer(ctx, tab: tab, outcome: .workspace(id: workspace.id), workspaceID: workspace.id)
            TabMoves.toWorkspace(tab, workspace: workspace, services: ctx.services, completion: reveal)
        })
        registry.bindEffect("tab.moveToSpace", requires: DaemonCapability.profiles.rawValue,
                            daemon: ctx.services.machines.local, effect: { invocation in
            guard let (tab, _) = ctx.daemonTab(invocation) else { return .done }
            guard let room = try ctx.optionalRoom(invocation["space"]) else { return .refused(RoomStrings.roomArgumentRequired) }
            return moveToSpace(ctx, tab: tab, room: room.id)
        })
        // Into the workspace the chosen window shows; the revealer makes that window key (Move Workspace to Window… for one tab).
        registry.bindEffect("tab.moveToWindow", requires: nil, effect: { invocation in
            guard let (tab, _) = ctx.daemonTab(invocation) else { return .done }
            guard let id = try ctx.window(invocation).state.workspaceID, let workspace = ctx.services.workspace(id: id) else {
                return .refused(RefusalStrings.noWorkspaceToActOn)
            }
            TabMoves.toWorkspace(tab, workspace: workspace, services: ctx.services,
                                 completion: revealer(ctx, tab: tab, outcome: .workspace(id: workspace.id), workspaceID: workspace.id))
            return .done
        })
        registry.bindEffect("tab.duplicateToNewSplit", effect: { duplicateToNewSplit($0, ctx) })
        registry.bind("palette.moveTabToNewWorkspace", invoke: { moveToNewWorkspace(ctx, $0, newWindow: false) })
        registry.bind("tab.moveToNewWindow", invoke: { moveToNewWorkspace(ctx, $0, newWindow: true) })
    }

    /// Duplicate Tab to New Split: Duplicate Tab's copy (a terminal in its folder, a browser at its page with its
    /// history, an agent chat), made next to the original, then moved to a new split toward `direction` (right by
    /// default) as New ▸ Placement moves a made tab (`NewAtPlacement.place`). One row for duplicate, then move.
    private static func duplicateToNewSplit(_ invocation: ActionInvocation, _ ctx: AppActionContext) -> ActionEffect {
        guard let (pane, id) = ctx.tab(invocation), let tab = pane.tab(id) else { return .done }
        let edges = ["left": "left", "up": "top", "down": "bottom"], edge = edges[invocation["direction"]?.stringValue ?? ""] ?? "right"
        let home = pane.pane, before = Set(home.tabs.map(\.id)), services = ctx.services, machineID = pane.daemon.machineID
        var only = invocation.onMachine(machineID)
        only.target = ActionTargetRef(kind: .tab, id: tab.id)
        guard ctx.registry.perform("duplicateTab", invocation: only) else { return .done }
        // The copy is the tab of this pane that was not in it before the duplicate, once the daemon made it (not its placeholder).
        NewAtPlacement.place({ home.tabs.first { !before.contains($0.id) && !ProvisionalTab.isProvisional(surface: $0.surface) }
                                 .flatMap { services.locateTab($0.id, onMachine: machineID) } },
                             from: pane, .split(edge: edge), ctx, finished: { _ in })
        return .done
    }

    /// Move Tab to Space moves only the tab: a tab alone in its workspace takes that workspace (a pin in the home
    /// session, as Move Workspace to Space), one with siblings moves to a new workspace pinned to the space.
    private static func moveToSpace(_ ctx: AppActionContext, tab: TabModel, room: ProfileID) -> ActionEffect {
        let services = ctx.services, home = services.machines.local
        guard let id = services.workspaceID(ofTab: tab), let workspace = services.workspace(id: id),
              let qualified = WindowProfiles.qualified(id, machines: services.machines) else { return .refused(RefusalStrings.noWorkspaceToActOn) }
        if WindowProfiles.membership(services.machines)?.pinned(qualified) == room { return .refused(RoomStrings.alreadyInRoom) }
        if let reason = TabPromotion.refusal(tab: tab, services: services) { return .refused(reason) }
        let alone = workspace.screens.flatMap(\.panes).flatMap(\.tabs).count == 1, session = qualified.session
        // action-wait-allow: a space pin has no store intent (Move Workspace to Space sends it the same way), so nothing local stands in.
        return .waiting(.daemonEcho) {
            var key: WorkspaceKey? = WorkspaceKey(rawValue: qualified.key)
            if !alone { key = await TabMoves.toNewWorkspace(tab, services: services) }
            guard let key else { return "move-tab-to-new-workspace failed (see the app log)" }
            return await home.failure("pin-workspace") { try await $0.pinWorkspace(session: session, key: key, to: room) }
        }
    }

    /// Move Tab to New Workspace, or to a New Window that shows the new workspace. On one of several
    /// selected tabs every selected tab goes, in strip order (`movingTabs`).
    private static func moveToNewWorkspace(_ ctx: AppActionContext, _ invocation: ActionInvocation, newWindow: Bool) {
        guard let (tab, _) = ctx.daemonTab(invocation), ctx.connection() != nil else { return }
        if let reason = TabPromotion.refusal(tab: tab, services: ctx.services) { return ctx.registry.refuse(reason) }
        let work: ActionWork = Task { [move = newWorkspaceMove(of: tab, with: ctx.movingTabs(invocation, tab), newWindow: newWindow, services: ctx.services)] in await move() }
        if !newWindow { ctx.registry.track(work) }
    }

    /// Move Tab to New Workspace / Window of `tabs` (`tab` first): read now; the move answers once its window is placed (nil) or why not.
    static func newWorkspaceMove(of tab: TabModel, with tabs: [TabModel], newWindow: Bool, services: AppServices) -> @MainActor () async -> ActionWorkFailure? {
        let windows = services.windows, origin = windows.moveOrigin(of: services.workspaceID(ofTab: tab))
        // Read before the await: whether this run may change the view (another's run opens the window behind), and its window.
        let allowed = ActionRunScope.viewChangeAllowed()
        let source = newWindow ? nil : services.landingWindow(tabWorkspace: services.workspaceID(ofTab: tab), workspaceID: nil)
        let preferred = newWindow ? nil : (source ?? windows.active)?.state
        if allowed, let source, let pane = services.locateTab(model: tab)?.1 { source.focus.followMovedTab(tab.id, from: pane.id) }
        return {
            guard let key = await TabMoves.toNewWorkspace(tabs.first ?? tab, services: services) else { return "move-tab-to-new-workspace failed (see the app log)" }
            await TabMoves.join(tabs.dropFirst(), workspace: key, services: services)
            windows.placeMoved(key.rawValue, from: origin, preferred: preferred, newWindow: newWindow, select: allowed)
            return nil
        }
    }

    private static func bindTabState(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        // Mark Tab Unread on any tab (`tab-mark-unread-v1`); an unread tab is read instead.
        registry.bind("palette.toggleTabUnread", run: { invocation in
            guard let (tab, pane) = ctx.daemonTab(invocation) else { return }
            // A read agent chat: acpmux marks it unread until it is shown again (cx-ncc.78), as the chat menu's row does.
            if !tab.showsUnread, tab.agentSession != nil, let view = ctx.services.agentTabs.existingView(tab.id) {
                let daemon = ctx.services.daemon(for: pane)
                let mark = AgentChatMarkUnread(acpmux: { await AgentPaneMarkUnread(view.model).run() },
                                               daemon: { try TabUnreadMark.set(true, tab: tab, daemon: daemon) })
                // task-owner: one mark; ends when acpmux or the daemon answers
                Task {
                    do { try await mark.run() } catch { ctx.refuse((error as? ActionFailure)?.message ?? RefusalStrings.describe(error)) }
                }
                return
            }
            try TabUnreadMark.toggle(tab, pane: pane, context: ctx)
        })
        registry.bind("reloadTab", invoke: { invocation in
            guard let (_, content) = ctx.visibleContent(invocation) else { return }
            if case .agent(let view) = content { return view.reloadForPerson() }
            guard case .browser(let entry) = content else { return ctx.refuse(RefusalStrings.terminalCannotReload) }
            if let chrome = entry.chrome { chrome.perform(.reload) } else { entry.tab.reload() }
        })
        // Full Width Tab: the pane's strip shows only the selected tab, across the strip (PaneFullWidthTabs).
        registry.bind("palette.toggleFullWidthTab", invoke: { invocation in
            guard let (pane, id) = ctx.tab(invocation) else { return }
            pane.toggleFullWidthTab(showing: id)
        })
        ActionTargetTitles.setPaletteState("palette.toggleFullWidthTab", in: registry) { ctx.services.windows.active?.focusedPane.map { ctx.services.paneFullWidthTabs.contains($0.paneKey) } ?? false }
        bindAudio(registry, ctx)
    }

    /// The mute actions (`BrowserTabAudio`): the strip's and the sidebar row's speakers run the toggles.
    private static func bindAudio(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        registry.bind(BrowserTabAudio.toggleActionID, invoke: { BrowserTabAudio.toggleMute(ctx, $0) })
        ActionTargetVisibility.hide(BrowserTabAudio.toggleActionID, in: registry) { [weak registry] invocation in
            guard invocation.actsOnTabSelection, let registry else { return false }
            return registry.withoutRefusals { !BrowserTabAudio.hasSelectionPages(ctx, invocation) }
        }
        ActionTargetTitles.set(BrowserTabAudio.toggleActionID, in: registry) { [weak registry] invocation in
            registry.flatMap { BrowserTabAudio.targetTitle($0, ctx, invocation) }
        }
        registry.bind("tab.muteAudio", invoke: { BrowserTabAudio.setMuted(true, ctx, $0) })
        registry.bind("tab.unmuteAudio", invoke: { BrowserTabAudio.setMuted(false, ctx, $0) })
        registry.bind("tab.muteOtherAudio", invoke: { BrowserTabAudio.muteOthers(ctx, $0) })
        registry.bind(BrowserTabAudio.workspaceToggleActionID, run: { invocation in
            try BrowserTabAudio.toggleWorkspaces(WindowMembershipHandlers.rowTargets(invocation, ctx), cache: ctx.services.cache)
        })
    }
}

extension TabHandlers {
    /// The view change after a tab move an action started, captured before
    /// any await (`ActionRunScope.viewChangeAllowed()`, the landing window): focus follows
    /// the tab into the window that will show it (an expectation set now,
    /// so a newer user choice wins), and the returned closure, called with
    /// whether the move landed, shows the workspace and makes the window
    /// key once the store holds the result. A run this client's user did
    /// not start changes nothing.
    @MainActor
    static func revealer(_ ctx: AppActionContext, tab: TabModel, outcome: TabDragOutcome,
                         workspaceID: String?) -> @MainActor (Bool) -> Void {
        let services = ctx.services
        let allowed = ActionRunScope.viewChangeAllowed()
        let source = services.landingWindow(tabWorkspace: services.workspaceID(ofTab: tab), workspaceID: nil)
        let landing = services.landingWindow(tabWorkspace: services.workspaceID(ofTab: tab), workspaceID: workspaceID) ?? source
        if allowed, let landing, let pane = services.locateTab(model: tab)?.1 { landing.focus.followMovedTab(tab.id, from: pane.id) }
        let daemon = services.machines.daemon(forTab: tab)
        return { landed in
            guard let reveal = services.actionReveal(outcome, allowed: allowed, landed: landed, window: landing, source: source) else { return }
            // After the store holds the result, like a drop.
            daemon.whenApplied(.generate()) { services.applyReveal(reveal, workspaceID: workspaceID, fallback: landing) }
        }
    }
}

/// Copy Workspace ID, Copy Pane ID, Copy Tab ID and Copy IDs (#27709, classic parity): the
/// workspace row menu, the pane and tab menus, the terminal's right-click menu and the palette.
/// The text is classic's (`WorkspaceSurfaceIdentifierClipboardText`: `key=value` lines, one
/// block per workspace) with the public ids the CLI resolves (`PublicIDTargetResolver`):
/// `ws_…`, `pane_…`, `tab_…`, never a workspace's durable key.
extension TabHandlers {
    /// `copy` writes the text (default the general pasteboard, `context.copy`).
    static func bindIdentifiers(into registry: ActionRegistry, context: AppActionContext, copy: (@MainActor (String) -> Void)? = nil) {
        let copy = copy ?? { context.copy($0) }
        // Every selected row, as classic's Copy Workspace IDs.
        registry.bindEffect("palette.copyWorkspaceID", requires: nil, effect: { invocation in
            copy(workspaceIDText(try WindowMembershipHandlers.rowTargets(invocation, context), refs: false))
            return .done
        })
        registry.bindEffect("palette.copyWorkspaceIDAndRef", requires: nil, effect: { invocation in
            copy(workspaceIDText(try WindowMembershipHandlers.rowTargets(invocation, context), refs: true))
            return .done
        })
        // The context helpers report a missing pane or tab themselves.
        registry.bindEffect("palette.copyPaneID", requires: nil, effect: { invocation in
            if let pane = context.daemonPane(invocation) { copy("pane_id=\(pane.id)") }
            return .done
        })
        registry.bindEffect("palette.copySurfaceID", requires: nil, effect: { invocation in
            if let (tab, _) = context.daemonTab(invocation) { copy("surface_id=\(tab.id)") }
            return .done
        })
        registry.bindEffect("palette.copyIdentifiers", requires: nil, effect: { invocation in
            guard let (tab, pane) = context.daemonTab(invocation) else { return .done }
            let workspace = context.services.daemon(for: pane).store.workspace(containing: pane.handle)
            if let text = WindowRules().identifiersText(workspace: workspace.map(publicID), pane: pane.id, surface: tab.id) { copy(text) }
            return .done
        })
    }

    /// The id `cmux … --workspace` and `--target workspace:` accept: the resource id on registry daemons.
    private static func publicID(_ workspace: WorkspaceModel) -> String { workspace.resourceID?.rawValue ?? workspace.id }

    /// One block per workspace, a blank line between them; with `refs`, each block leads with its
    /// `--target` form (Rust's `tabs::workspace_id_text`).
    private static func workspaceIDText(_ workspaces: [WorkspaceModel], refs: Bool) -> String {
        WindowRules().workspaceIDText(workspaces.map(publicID), refs: refs) ?? ""
    }
}
