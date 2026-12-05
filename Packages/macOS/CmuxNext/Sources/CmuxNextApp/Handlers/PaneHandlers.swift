import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextLayout
import CmuxNextTabs
import CmuxNextWindowRules

/// Pane and split actions (category `.pane` except columns and screens):
/// split in four directions, focus, swap, resize, equalize, zoom, close,
/// rename, and workspace font size. Structure changes are daemon commands;
/// divider moves go through the layout model so they carry a gesture
/// transaction like a drag.
enum PaneHandlers {
    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        bindSplits(registry, ctx)
        bindFocus(registry, ctx)
        bindSizing(registry, ctx)
        PaneHandlers.bindPaneVerbs(into: registry, context: ctx)
    }

    // MARK: Geometry helpers

    /// The pane next to `pane` in `direction` on its screen, by displayed
    /// frames and the window's focus history (the most recently focused of
    /// several adjacent panes, and of a strip column; focus.md section 4a).
    static func neighbor(of pane: LayoutPaneID, direction: LayoutDirection, in content: WorkspaceContentController) -> LayoutPaneID? {
        guard let screen = content.layoutModel.screen(containing: pane) else { return nil }
        // One logical line: docked columns before and after the strip. The frames of `pane`'s own screen,
        // active or not: what opens beside a chat on a screen the person left reads that screen (#28044).
        let frames = content.layoutView.navigationFrames(ofScreenContaining: pane)
        return FocusNavigation.neighbor(of: pane, direction: direction, frames: frames,
                                        recency: content.recentPanes,
                                        columns: screen.layout.columns.map(\.root.panes))
    }

    static func focus(_ pane: LayoutPaneID, in content: WorkspaceContentController) {
        content.focus.send(.focusPane(pane.rawValue, source: .intent))
    }

    /// A pane-navigation key (Focus Pane Left, Next Pane, a pane number, a column key) moves focus
    /// where the person asked, so the layout records a keyboard move: no without-a-click flash.
    static func focusByKey(_ pane: LayoutPaneID, in content: WorkspaceContentController, _ invocation: ActionInvocation) {
        DebugPaneFocus.began(content.focus)
        content.layoutModel.focus(pane, notify: false, source: .keyMove(byPerson: invocation.isPersonsOwnRun))
        focus(pane, in: content)
    }

    // MARK: Splits

    private static func bindSplits(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        let splits: [(ActionID, PaneDirection)] = [("splitRight", .right), ("splitDown", .down), ("splitLeft", .left), ("splitUp", .up)]
        for (id, direction) in splits {
            registry.bind(id, invoke: { split(ctx, $0, direction: direction) })
        }
        registry.bind("newPaneAutoLayout", invoke: { invocation in
            guard let focused = ctx.paneController(invocation), focused.workspace != nil else { return }
            // Zellij's new pane: the largest shown scrolling pane, never a docked
            // column; a run that names a pane splits that one (PanePlacementRouting).
            let pane = PanePlacementRouting.autoLayoutTarget(ctx, invocation, from: focused)
            let aimed = pane === focused ? invocation : PanePlacementRouting.aimed(invocation, at: pane.pane, on: pane.daemon.machineID, from: focused)
            // The longer side first; the other axis when only it has room; split refuses when neither has.
            let (preferred, fitting) = PanePlacementRouting.autoLayoutDirection(ctx, pane)
            // Its terminal runs where the focused pane's would (a Cloud tab's machine, CloudTool), not where the target's tab says.
            let machine: CloudTool.Decided = pane === focused ? .fromPane
                : .decided(CloudTool.of(.terminal, pane: focused.pane, invocation: invocation, cwd: invocation["cwd"]?.stringValue, services: ctx.services))
            split(ctx, aimed, direction: fitting ?? preferred, machine: machine)
        })
    }

    /// Splits the targeted pane (a shown one or any daemon pane, so the CLI
    /// can split a background workspace). Left and up split right or down with the new pane first (`split-before-v1`),
    /// or on an older daemon split, then swap the original into the new slot, so the new pane lands on
    /// that side. A shown workspace focuses the new pane.
    static func split(_ ctx: AppActionContext, _ invocation: ActionInvocation, direction: PaneDirection, insertion: DividerInsertion? = nil,
                      machine: CloudTool.Decided = .fromPane) {
        guard let pane = ctx.daemonPane(invocation) else { return }
        let controller = ctx.services.paneController(for: pane)
        // A person's split of a browser tab, the New Tab page or a chat opens the New Tab page (cx-jfo7),
        // unless it asked for a terminal (the chat header's Terminal).
        // A divider's Insert New ▸ (DividerInsertion) is always a plain split between its two panes.
        let page = insertion == nil && !invocation.opensTerminal && NewTabPage.splitsToPage(controller, direction: direction, byPerson: invocation.origin == .user)
        // A person's terminal split of a Cloud tab runs on its machine (cmux#57249), made where this plan puts any
        // split's terminal (CloudTool): one split, never a tab in this pane moved after; a divider's Insert New names its
        // place. Cmd-D and Cmd-Shift-D from a Cloud chat open the New Tab page as from any chat, its chips on that chat's
        // agent and Cloud (NewTabPage.startAs; Austin, 2026-12-02: "it should open the gui chat with whatever is selected's settings").
        let cloud = page ? nil : machine.tool(.terminal, pane: pane, invocation: invocation, namesPlace: insertion != nil,
                                              cwd: invocation["cwd"]?.stringValue, services: ctx.services)
        // The pane's own daemon: a CLI run can target a pane of a machine
        // other than the active window's.
        let daemon = ctx.services.daemon(for: pane)
        // A Cloud terminal's own open refuses an offline home with the machine's words (RemoteTerminalService.openTerminal).
        guard cloud != nil || daemon.connection != nil else { return ctx.refuse(MiscHandlerStrings.daemonOffline) }
        let content = controller?.workspace
        let handle = pane.handle
        let workspace = ctx.services.workspaceKey(of: pane)
        let keep = invocation["keep"]?.boolValue == true ? true : nil
        let logger = ctx.services.daemon.logger
        // The one tool-split rule (AppServices.toolSplit, cx-yihq): never a new column; from the
        // docked chat, a person's terminal opens as a tab in the strip (its cwd the explicit one,
        // else the chat's, else the daemon's resolver, NEW-TERMINAL-INHERITS-CWD).
        let tool: ToolSplitDecision = insertion != nil ? .split : ctx.services.toolSplit(from: pane, edge: edge(direction), byPerson: invocation.origin == .user)
        // The plan is Rust's (cmux-window-rules `tabs::panes::split`): the folder is the explicit one,
        // else home when Ghostty's `split-inherit-working-directory` is false (NewTerminalStart), else the
        // split tab's (a terminal's, or an agent chat's exact folder), else the selected or first tab's.
        let explicit = invocation["cwd"]?.stringValue
        let uninherited = explicit == nil ? NewTerminalStart.uninherited(.split, services: ctx.services, daemon: daemon, besides: controller?.selectedTab) : nil
        let folders = WindowRules.SplitFolders(
            explicit: explicit, uninherited: uninherited,
            inherited: (explicit ?? uninherited) == nil ? NewTerminalStart.inherited(besides: controller?.selectedTab, in: pane, services: ctx.services) : nil,
            selected: controller?.selectedTab?.cwd, first: pane.tabs.first?.cwd
        )
        let toolName = switch tool {
        case .split: "split"
        case .refused: "refused"
        case .tab: "tab"
        case .besideDock: "besideDock"
        }
        guard let plan = WindowRules().split(WindowRules.SplitFacts(direction: direction.rawValue, folders: folders, tool: toolName,
                                                                    page: page, shown: controller != nil)) else {
            return ctx.refuse(MiscHandlerStrings.daemonOffline)
        }
        let cwd = plan.cwd
        let planEdge = PaneEdge(rawValue: plan.edge) ?? edge(direction)
        switch (plan.action, tool) {
        case ("pageSplit", _):
            if let controller { NewTabPage.split(controller, edge: planEdge, startAs: NewTabPage.startAs(from: controller)) }
            return
        case ("refuse", .refused(let reason)):
            return ctx.refuse(reason)
        case ("stripPage", .tab(let strip)), ("stripTerminal", .tab(let strip)):
            if let content = strip.workspace { focus(strip.layoutPaneID, in: content) }
            if plan.action == "stripPage" { return strip.newTabPage() }
            if let cloud { cloud.openTerminal(in: strip.pane, services: ctx.services); return }
            return strip.newTerminalTab(cwd: plan.tabCwd, keep: keep, fromSelectedTab: true, daemonResolvesCwd: true)
        case ("dockPage", .besideDock(let dock)):
            // Every direction is a column on the dock's right: the pinned dock neither splits nor moves.
            NewTabPage.split(dock, edge: planEdge, startAs: NewTabPage.startAs(from: dock))
            return
        case ("dockColumn", .besideDock(let dock)):
            // A Cloud terminal aimed at the dock: the daemon makes a tab aimed at a lone dock a column right of it.
            if let cloud { cloud.openTerminal(in: dock.pane, services: ctx.services); return }
            let size = dock.workspace.flatMap { workspaceProjectedNewColumnTerminalSize($0, after: dock.layoutPaneID) }
            dock.workspace?.newColumn(after: dock.layoutPaneID, options: SpawnOptions(cwd: cwd, size: size, workspace: workspace, keep: keep))
            return
        default:
            break
        }
        let axis: SplitAxis = plan.horizontal ? .horizontal : .vertical
        let sizing = insertion?.sizing ?? controller.flatMap { content?.layoutModel.splitSizingChanges(splitting: $0.layoutPaneID, axis: axis) } ?? []
        let daemonDirection = SplitDirection(rawValue: plan.daemonDirection) ?? .right
        let swapTowards = plan.swapTowards.flatMap(PaneDirection.init(rawValue:))
        if let cloud {
            // The same split, its pane holding a terminal of the Cloud machine: one `new-remote-terminal-tab {split}` once
            // the machine made the terminal, with this split's sizing shown as it is asked for (not while the machine works),
            // and the new pane takes the focus as a local one does.
            cloud.openTerminal(in: pane, split: daemonDirection, before: swapTowards != nil, committing: {
                let shown = content?.layoutModel.showSplitSizing(sizing)
                return { content?.layoutModel.settleSplitSizing(shown, landed: $0) }
            }, services: ctx.services)
            return
        }
        let intent = content?.beginFocusIntent()
        let splitSize = controller.flatMap { paneProjectedSplitTerminalSize($0, axis: axis, insertFirst: swapTowards != nil) }
        let command = PaneSplitCommand(pane: handle, direction: daemonDirection,
                                       options: SpawnOptions(cwd: cwd, size: splitSize, workspace: workspace, keep: keep), swapTowards: swapTowards, around: insertion?.around)
        // Cmd+D (and Split Left/Up with `split-before-v1`) on a daemon with client keys: the new pane shows and takes focus
        // in this frame (plans/cmux-next/remote-state-ownership.md S3); otherwise after the reply.
        let provisional = command.isOptimistic(on: daemon) ? ProvisionalPane() : nil
        if let provisional { content?.focus.expect(.tab(provisional.tabID), generation: intent) } // its id is stable through the confirm; its surface is not
        // The window's keys wait until the new pane has the keyboard (cx-wb5.76): on the old path
        // focus moves only after the reply; on the optimistic path the provisional view stays (it
        // attaches when the daemon confirms) and takes keys by terminal id at once (cx-wb5.78).
        let window = content == nil ? nil : controller?.view.window
        let keys = ctx.services.keyRouter.creationInputCoordinator.begin(in: window, generation: intent, earlyTab: daemon.queuesCreatingInput ? provisional?.tabID : nil, tab: provisional?.tabID, machine: daemon.machineID)
        // The provisional pane is in the store now, and the window lays it out and mounts it in this
        // turn, so it draws in the key's frame (instant-new-surfaces), not after a main-actor hop.
        // The split and the even sizing of its chain are one gesture: hold the chain's target
        // before waiting for the daemon even on the compatibility path. Optimistic splits also
        // show their provisional pane in this frame; older daemons cannot show that pane until
        // the reply, but their existing chain must not wait for a second sizing phase. The ratio
        // intents go once the daemon made the split.
        let shownSizing = content?.layoutModel.showSplitSizing(sizing)
        if provisional == nil { content?.layoutView.syncWithModel() }
        let intended = provisional.map { provisional in
            defer { BenchSpans.measure("split.layout") { content?.applyCurrent() } }
            return BenchSpans.measure("split.intend") { command.intendNow(on: daemon, provisional: provisional) }
        }
        // An optimistic split joins the workspace's creates, as New Column and New Row do
        // (`WorkspaceContentController.createInKeysTurn`): it goes out once the create before it is in the store, so a
        // quick second Cmd-D on the first one's stand-in names the daemon's pane (P0 2026-10-30).
        let previous = intended == nil ? nil : content?.pendingCreate
        let work: ActionWork = Task {
            var landed = false
            defer { ctx.services.keyRouter.creationInputCoordinator.resolve(keys, landed: landed, in: window) }
            defer { content?.layoutModel.settleSplitSizing(shownSizing, landed: landed) } // sent once the split landed, else dropped
            await previous?.value
            do {
                let created = if let intended {
                    try await intended()
                } else {
                    try await command.send(on: daemon)
                }
                BenchSpans.mark(provisional == nil ? "split.reply" : "split.reply.optimistic")
                if provisional == nil { content?.expectFocus(on: created.surface, generation: intent) }
                landed = true
                return nil
            } catch is PaneSplitCancelled {
                return nil // the person closed the new pane first
            } catch {
                logger.error("split failed: \(String(describing: error), privacy: .public)")
                return .create("split", error)
            }
        }
        if intended != nil { content?.pendingCreate = work }
        // A refusal never vanishes: the stand-in rolls back and the refusal shows where refusals show (rule a).
        ctx.registry.trackRollingBack(ActionID(rawValue: plan.splitAction), work)
    }

    static func edge(_ direction: PaneDirection) -> PaneEdge {
        switch direction {
        case .left: .left
        case .right: .right
        case .up: .top
        case .down: .bottom
        }
    }

    // MARK: Focus

    private static func bindFocus(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        let directions: [(ActionID, LayoutDirection)] = [("focusLeft", .left), ("focusRight", .right), ("focusUp", .up), ("focusDown", .down)]
        for (id, direction) in directions {
            registry.bind(id, invoke: { invocation in
                // The Chief panel is a pane of the window frame: a move from it goes back to the stage, and a
                // move off the stage's edge goes into it (user 2026-11-06).
                let window = invocation.target == nil ? ctx.services.windows.active : nil
                if window?.moveFocusFromChiefPanel(toward: direction) == true { return }
                guard let pane = ctx.paneController(invocation), let content = pane.workspace else { return }
                guard let next = neighbor(of: pane.layoutPaneID, direction: direction, in: content) else {
                    if window?.moveFocusIntoChiefPanel(toward: direction) == true { return }
                    return ctx.refuseQuietly(RefusalStrings.noPaneInDirection(RefusalStrings.direction(direction)))
                }
                focusByKey(next, in: content, invocation)
            })
        }
        registry.bind("focusPreviousPane", invoke: { cycleFocus(ctx, $0, offset: -1) })
        registry.bind("focusNextPane", invoke: { cycleFocus(ctx, $0, offset: 1) })
        registry.bind("focusPaneByNumber", invoke: { invocation in
            guard let pane = ctx.paneController(invocation), let content = pane.workspace,
                  let screen = content.layoutModel.screen(containing: pane.layoutPaneID) else { return }
            guard let number = invocation["index"]?.intValue ?? ctx.refuse(RefusalStrings.indexRequired) else { return }
            // Focus Next Pane's order; 9 is always the last pane, as Cmd-9 is the last workspace (Rust's `tabs::pane_by_number`).
            let order = screen.layout.visualPanes
            guard let index = WindowRules().paneByNumber(number, count: order.count), order.indices.contains(index) else {
                return ctx.refuseQuietly(RefusalStrings.noPaneWithNumber)
            }
            focusByKey(order[index], in: content, invocation)
        })
    }

    private static func cycleFocus(_ ctx: AppActionContext, _ invocation: ActionInvocation, offset: Int) {
        guard let pane = ctx.paneController(invocation), let content = pane.workspace,
              let screen = content.layoutModel.screen(containing: pane.layoutPaneID) else { return }
        let order = screen.layout.visualPanes
        guard order.count > 1, let index = order.firstIndex(of: pane.layoutPaneID) else {
            return ctx.refuseQuietly(RefusalStrings.screenHasOnePane)
        }
        focusByKey(order[(index + offset + order.count) % order.count], in: content, invocation)
    }

    // MARK: Sizing

    private static func bindSizing(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        let resizes: [(ActionID, LayoutDirection)] = [("resizePaneLeft", .left), ("resizePaneRight", .right), ("resizePaneUp", .up), ("resizePaneDown", .down)]
        for (id, direction) in resizes {
            registry.bind(id, invoke: { invocation in
                guard let pane = ctx.paneController(invocation), let content = pane.workspace else { return }
                if !PaneResize.press(pane.layoutPaneID, direction, model: content.layoutModel, view: content.layoutView) {
                    ctx.refuseQuietly(RefusalStrings.noDividerToMove(RefusalStrings.direction(direction)))
                }
            })
        }
        registry.bind("equalizeSplits", invoke: { invocation in
            guard let content = ctx.content(invocation), let screen = content.layoutModel.activeScreen else { return }
            // One shared path: split ratios and, on columns, every column shown side by side (Home's chat included).
            if content.layoutView.equalize(screen: screen.id) == .nothingToEqualize {
                ctx.refuseQuietly(RefusalStrings.screenHasNoSplits)
            }
        })
        // The zoom shows in the key's turn (a store intent, then the window's layout, where its motion starts); a refusal takes it back.
        registry.bindEffect("toggleSplitZoom", effect: { invocation in
            guard let pane = ctx.daemonPane(invocation) else { return .done }
            return showNow(ctx, pane) { $0.zoomEffect(pane.handle) }
        })
        ActionTargetTitles.setPaletteState("toggleSplitZoom", in: registry) { ctx.services.windows.active?.focusedPane.map { p in p.workspace?.workspace.screens.contains { $0.zoomedPane == p.pane.handle } ?? false } ?? false }
    }
}
