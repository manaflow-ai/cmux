import AppKit
import CmuxNextDesign
import CmuxNextActions
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextFiles
import CmuxNextLayout
import CmuxNextTabs
import CmuxNextTerminalSharing
import CmuxNextWindowRules

/// Tab actions (category `.tab` except `tabGroup.*`): create, close,
/// select, reorder, rename, pin, and move to other panes, splits, columns,
/// workspaces, and windows. Every change is a daemon command; the strip
/// shows it through the store (a store intent where one exists).
enum TabHandlers {
    static func bind(into registry: ActionRegistry, context ctx: AppActionContext) {
        bindLifecycle(registry, ctx)
        bindSelection(registry, ctx)
        bindMoves(registry, ctx)
        bindMetadata(registry, ctx)
        TabHandlers.bindMoreActions(into: registry, context: ctx)
        PaneTabBarHandlers.bind(into: registry, context: ctx)
        TabRestart.bind(into: registry, context: ctx)
        ConnectedDevicesAction.bind(into: registry, settings: ctx.services.settings, refuse: { ctx.refuse($0) }, notATerminal: RefusalStrings.notATerminal) { ctx.daemonTab($0).flatMap { ctx.services.cache.existingTerminal($0.tab.id)?.session } }
        registry.bindEffect("debug.tabBarPlayground", effect: { [playground = TabBarPlaygroundWindow()] _ in playground.show(); return .done })
    }

    private static func bindLifecycle(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        registry.bind("newSurface", invoke: { TabLifecycle.newTerminal(ctx, $0, slot: TabLifecycle.keySlot(ctx, $0)) })
        registry.bind("newTab.default", invoke: { TabLifecycle.newTabOfPaneKind(ctx, $0) })
        registry.bind("newTab.ofKind", invoke: { TabLifecycle.newTabOfPaneKind(ctx, $0, followsSetting: false) })
        registry.bind("newTab.toRight", invoke: { TabLifecycle.newTabOfPaneKind(ctx, $0, position: .afterCurrent) })
        // Cmd-T's tab in a named place, whatever `tabs.newTabPosition` says (Lawrence 2026-10-20).
        registry.bind("newTab.afterCurrent", invoke: { TabLifecycle.newTabOfPaneKind(ctx, $0, position: .afterCurrent) })
        registry.bind("newTab.atStart", invoke: { TabLifecycle.newTabOfPaneKind(ctx, $0, position: .start) })
        registry.bind("newTab.atEnd", invoke: { TabLifecycle.newTabOfPaneKind(ctx, $0, position: .end) })
        registry.bind(NewTabPage.action, invoke: { ctx.paneController($0)?.newTabPage() })
        registry.bind(NewTabSubmit.action, invoke: { NewTabSubmit.run($0, ctx) })
        registry.bind(NewTabPage.focusLocation, invoke: { ctx.paneController($0)?.focusLocation($0) })
        registry.bind("openBrowser", invoke: { TabLifecycle.newBrowser(ctx, $0, slot: TabLifecycle.keySlot(ctx, $0)) })
        registry.bind("openBrowser.webkit", invoke: { TabLifecycle.newBrowser(ctx, $0, engine: .webkit) })
        let chromiumReason: @MainActor () -> String? = { ctx.services.cache.browserTabs.cefUnavailableReason() }
        registry.bind("openBrowser.chromium", unavailable: chromiumReason, invoke: { TabLifecycle.newBrowser(ctx, $0, engine: .cef) })
        registry.bind("browser.openInChromium", unavailable: chromiumReason, invoke: { TabLifecycle.reopen(ctx, $0, on: .cef) })
        registry.bind("browser.openInWebKit", invoke: { TabLifecycle.reopen(ctx, $0, on: .webkit) })
        registry.bind("closeTab", invoke: { TabLifecycle.close(ctx, $0) })
        // Close Other Tabs keeps every selected tab when the menu is on one of several (Chrome).
        // Each close names what it closes; with nothing to close the row is disabled with the reason. The tab it starts from stays and is selected (cmux-ad i7).
        let closes: [(ActionID, String, @MainActor (AppActionContext, ActionInvocation, PaneController, StripTabID) -> [StripTabID])] = [
            ("closeOtherTabsInPane", RefusalStrings.noOtherTabsToClose, { ctx, invocation, pane, id in
                pane.stripModel.closedByCloseOthers(keepingAll: ctx.actingTabs(invocation, pane, id)) }),
            ("closeTabsToRight", RefusalStrings.noTabsToTheRight, { _, _, pane, id in pane.stripModel.closedByCloseToRight(of: id) }),
            ("closeTabsToLeft", RefusalStrings.noTabsToTheLeft, { _, _, pane, id in pane.stripModel.closedByCloseToLeft(of: id) }),
        ]
        for (id, none, closing) in closes {
            registry.bind(id, invoke: { invocation in
                guard let (pane, tab) = ctx.tab(invocation) else { return }
                let closed = closing(ctx, invocation, pane, tab)
                guard !closed.isEmpty else { return ctx.refuse(none) }
                CloseUndoToasts.close(in: pane, closed, selecting: pane.stripModel.selectionKeeping(tab, kept: id == "closeOtherTabsInPane" ? ctx.actingTabs(invocation, pane, tab) : []))
            })
            ctx.setTargetReason(id) { invocation in
                ctx.tab(invocation).flatMap { pane, tab in closing(ctx, invocation, pane, tab).isEmpty ? none : nil }
            }
        }
        registry.bind("duplicateTab", invoke: { invocation in
            guard let (pane, clicked) = ctx.tab(invocation) else { return }
            let ids = ctx.actingTabs(invocation, pane, clicked)
            let (actions, refusal) = duplicates(ids, in: pane, ctx)
            if let refusal { return ctx.refuse(refusal) }
            for (id, action) in zip(ids, actions) {
                switch action {
                case "browser":
                    // Same engine as the original (cookies live in one engine), next to it, with its history.
                    if let tab = pane.tab(id) { BrowserTabDuplicate(pane: pane).open(tab) }
                case "localBrowser": pane.newBrowserTab(url: ctx.services.cache.existingBrowser(id.rawValue)?.tab.state.url)
                case "agent": pane.duplicateAgentTab(id.rawValue, then: NewTabSlot.placing(after: pane.tab(id), joins: true, services: ctx.services, then: nil))
                case "terminal":
                    // Right after the original, in its group, as a browser tab's duplicate goes (BrowserTabDuplicate).
                    pane.newTerminalTab(cwd: pane.tab(id)?.cwd, then: NewTabSlot.placing(after: pane.tab(id), joins: true, services: ctx.services, then: nil))
                case "settings": // Settings opens more than once; the copy goes beside the clicked tab (openNew uses the focused pane)
                    if invocation.allowsViewChange { pane.focusContent() }
                    ctx.services.pages.openNew(.settings, in: pane.view.window?.delegate as? WindowController, focus: invocation.allowsViewChange)
                default: continue // one tab per page per window: the page is already there; another Mac's chat stays there
                }
            }
        })
        // A page tab or another Mac's chat alone (or a selection of only those) has nothing to duplicate:
        // omit Duplicate Tab from right-click menus while keeping the CLI/MCP/palette refusal reason.
        ActionTargetVisibility.gate("duplicateTab", in: registry) { invocation in
            ctx.tab(invocation).flatMap { pane, clicked in duplicates(ctx.actingTabs(invocation, pane, clicked), in: pane, ctx).refusal }
        }
        ctx.services.closedTabs = ClosedTabsFeed(services: ctx.services)
        // Cmd-Shift-T (reopen-closed.md 4): the newest closed group of the key window at any
        // level, from the daemon's closed history (the only one); a window the app closed is a
        // `window` group there (`window-records-v1`). With no group to reopen (an older daemon, a
        // record write that failed) the app's registry reopens the last closed window.
        registry.bind("reopenClosedBrowserPanel", invoke: { invocation in
            let windowID = ctx.services.windows.active?.state.id
            if invocation.origin == .user, let device = ctx.services.machines.studio {
                let after = DaemonClosedHistory.newest(for: windowID, in: ctx.services)?.item.closedAtMs
                if device.reopenLatest(in: windowID, after: after) { return }
            }
            DaemonClosedHistory.reopenNext(in: ctx.services, pick: { DaemonClosedHistory.newest(for: windowID, in: ctx.services) }, onEmpty: {
                if ctx.services.windows.reopenClosedWindow() { return nil }
                if !DaemonClosedHistory.isServed(in: ctx.services) {
                    let reason = RefusalStrings.needsDaemonCapability(DaemonCapability.stateResources.rawValue)
                    ctx.refuse(reason); return ActionWorkFailure(refusal: .unavailable, reason: reason)
                }
                ctx.refuseQuietly(RefusalStrings.noRecentlyClosedTab); return nil
            })
        })
    }

    /// What Duplicate Tab does with each of `ids` (Rust's `tabs::duplicate`), else why it copies none. Another Mac's chat is skipped as a page is (its session never leaves that Mac).
    private static func duplicates(_ ids: [StripTabID], in pane: PaneController, _ ctx: AppActionContext) -> (actions: [String], refusal: String?) {
        let chats = ctx.services.agentTabs, ruled = WindowRules().duplicate(ids.map { id in
            let tab = pane.tab(id)
            return WindowRules.DuplicateFacts(browser: tab?.kind == .browser, localBrowser: id.rawValue.hasPrefix(LocalBrowserTab.prefix),
                                              agent: ctx.services.agentTabs.isAgentTab(id.rawValue),
                                              localPage: id.rawValue.hasPrefix(LocalPageTab.prefix), page: tab?.page != nil)
        })?.enumerated().map { $1 == "agent" && chats.lookup(ids[$0].rawValue)?.record.host != chats.localHost ? "elsewhere" : $1 } ?? []
        // Settings is the one page that opens in more than one tab (Rust's rule skips every page).
        let settings = ids.map { ctx.services.pages.page(ofTab: $0.rawValue) == .settings || pane.tab($0)?.page == InternalPageID.settings.rawValue }
        let actions = ids.indices.map { settings[$0] ? "settings" : ruled.indices.contains($0) ? ruled[$0] : "skip" }
        return actions.contains { !["skip", "elsewhere"].contains($0) } ? (actions, nil) : ([], actions.contains("elsewhere") ? RefusalStrings.agentTabOtherHost : RefusalStrings.pageTabOpensOnce)
    }

    private static func bindSelection(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        registry.bind("navigate.next", invoke: { _ in PreviousNext.step(by: 1, ctx.services) })
        registry.bind("navigate.previous", invoke: { _ in PreviousNext.step(by: -1, ctx.services) })
        registry.bind("nextSurface", invoke: { ctx.paneController($0)?.selectAdjacent(1) })
        registry.bind("prevSurface", invoke: { ctx.paneController($0)?.selectAdjacent(-1) })
        registry.bind("selectSurfaceByNumber", invoke: { invocation in
            guard let pane = ctx.paneController(invocation) else { return }
            guard let number = invocation["index"]?.intValue ?? ctx.refuse(RefusalStrings.indexRequired) else { return }
            // The tabs the strip shows: a member of a collapsed group has no visible number.
            let ids = pane.stripModel.visibleOrderedTabs.map(\.id)
            guard !ids.isEmpty else { return ctx.refuseQuietly(RefusalStrings.paneHasNoTabs) }
            // 9 always selects the last tab (Rust's `tabs::tab_by_number`).
            guard let index = WindowRules().tabByNumber(number, count: ids.count), ids.indices.contains(index) else { return }
            pane.select(ids[index])
        })
        // `palette.goToTab` is an alias of `tab.search`, which TabSearchHandlers binds (a tab target
        // reveals the tab, as here; no target opens Search Tabs). A second bind here replaced it.
        // `cmux tab <id> focus`: the same path, by target.
        registry.bind("tab.focus", invoke: { invocation in
            guard let ref = invocation.target ?? ctx.scope(invocation).tab.map({ ActionTargetRef(kind: .tab, id: $0.id.rawValue) })
                ?? ctx.refuse(RefusalStrings.tabArgumentRequired) else { return }
            reveal(tabID: ref.id, ctx: ctx)
        })
        // `cmux pane <id> focus` / `cmux screen <id> focus`: the same reveal, by target.
        registry.bind("pane.focus", invoke: { invocation in
            guard let ref = invocation.target, ref.kind == .pane else { return ctx.refuse(RefusalStrings.paneArgumentRequired) }
            revealPane(paneID: ref.id, invocation: invocation, ctx: ctx)
        })
        registry.bind("screen.focus", invoke: { invocation in
            guard let ref = invocation.target, ref.kind == .screen else { return ctx.refuse(RefusalStrings.noScreen("")) }
            revealScreen(screenID: ref.id, ctx: ctx)
        })
    }

    /// Shows the tab in the window that lists its workspace (the active
    /// window takes the workspace when no window lists it), selects it and
    /// focuses its pane. Selection is the window's (state-ownership.md 3);
    /// the change is saved in the window's record at once.
    static func reveal(tabID: String, ctx: AppActionContext) {
        // tab.focus and Go to Tab focus by purpose (`focuses`); any other
        // caller only with the run's view-change permission.
        guard ActionRunScope.viewChangeAllowed() else { return }; let located = ctx.services.locateTab(tabID)
        guard let paneModel = located?.1 ?? ctx.services.windows.controllers.lazy.compactMap({ $0.content?.panes.values.first { $0.stripModel.tab(StripTabID(tabID)) != nil }?.pane }).first ?? ctx.notFound(RefusalStrings.noTab(tabID)),
              let (workspace, screen) = owner(of: paneModel, ctx) ?? ctx.notFound(RefusalStrings.noTab(tabID)) else { return }  // a strip-only tab: local-page:mac-screen:… (run 46125220823)
        let chat = located?.0, tabs = ctx.services.madeAgentTabs, key = chat.flatMap { tabs?.tabKey(of: $0) } // an agent chat's page is made at focus, not a turn later (show-tab --wait)
        if chat?.agentSession != nil, let tabs, let key { tabs.pageStampBook.mark("focus_requested", "\(key)", page: tabs.views[key]?.model) }
        reveal(workspace: workspace, screen: screen, pane: paneModel, tab: located?.0.id ?? tabID, ctx: ctx)
        if chat?.agentSession != nil, let tabs, let key, tabs.views[key] == nil, ctx.services.launchReveal.isReady(.pane), !tabs.isNewTabPage(key.key, machine: key.machine) { _ = tabs.view(for: key.key, machine: key.machine) }
    }

    /// pane.focus: the pane's workspace and screen shown, the pane focused.
    /// On the invocation's machine; a bare id two machines share is refused (cmux#30755).
    static func revealPane(paneID: String, invocation: ActionInvocation, ctx: AppActionContext) {
        guard ActionRunScope.viewChangeAllowed() else { return }
        guard let pane = ctx.targetPane(paneID, invocation) ?? ctx.notFound(RefusalStrings.noPaneID(paneID)),
              let (workspace, screen) = owner(of: pane, ctx) ?? ctx.notFound(RefusalStrings.noPaneID(paneID)) else { return }
        reveal(workspace: workspace, screen: screen, pane: pane, tab: nil, ctx: ctx)
    }

    /// screen.focus: the screen's workspace shown, the screen selected.
    static func revealScreen(screenID: String, ctx: AppActionContext) {
        guard ActionRunScope.viewChangeAllowed() else { return }
        // Each machine's index, local first (the order `allWorkspaces` walked).
        for daemon in ctx.services.machines.daemons {
            if let screen = daemon.store.screen(idOrResource: screenID), let workspace = daemon.store.workspace(holding: screen) {
                return reveal(workspace: workspace, screen: screen, pane: nil, tab: nil, ctx: ctx)
            }
        }
        let _: Bool? = ctx.notFound(RefusalStrings.noScreen(screenID))
    }

    /// The workspace and screen holding this very `pane`, from each machine's index (O(machines)).
    private static func owner(of pane: PaneModel, _ ctx: AppActionContext) -> (WorkspaceModel, ScreenModel)? {
        ctx.services.machines.daemons.lazy.compactMap { $0.store.location(of: pane) }.first.map { ($0.workspace, $0.screen) }
    }

    /// The one reveal of tab.focus, pane.focus and screen.focus: the window
    /// that lists `workspace` shows it, `screen` is selected there, then
    /// `tab` (selected and focused) or `pane` (focused); the window's record
    /// is saved and the window raised.
    private static func reveal(workspace: WorkspaceModel, screen: ScreenModel, pane: PaneModel?, tab: String?, ctx: AppActionContext) {
        guard let controller = ctx.window(showing: workspace.id) ?? ctx.refuse(RefusalStrings.noWindowOpen) else { return }
        ctx.services.show(in: controller, workspace: workspace, screen: screen, pane: pane, tab: tab)
        ctx.services.windows.recordSaver.stateDidChange(controller.state)
        if let window = controller.window { WindowActivation.show(window, .raise) }
    }

    private static func bindMoves(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        // Each move says why it has nowhere to go: its menu row is disabled with the reason, a run is refused with it.
        // A pinned tab moves among the pinned tabs, an unpinned one among the rest (Chrome): the daemon puts a move across the boundary back.
        typealias Destination = @MainActor @Sendable (PaneController, StripTabID) -> (PaneController, Int)?
        let toward = { (direction: LayoutDirection) -> (String, Destination) in
            (RefusalStrings.noPaneInDirectionOfTab(RefusalStrings.direction(direction)), { pane, _ in end(of: neighborPane(of: pane, direction)) })
        }
        let moves: [(ActionID, (String, Destination))] = [
            ("moveSurfaceLeft", (RefusalStrings.tabAtEdge, { pane, id in pane.stripModel.moveIndex(of: id, by: -1).map { (pane, $0) } })),
            ("moveSurfaceRight", (RefusalStrings.tabAtEdge, { pane, id in pane.stripModel.moveIndex(of: id, by: 1).map { (pane, $0) } })),
            ("moveSurfaceToPreviousPane", (RefusalStrings.screenHasNoOtherPane, { pane, _ in end(of: siblingPane(of: pane, offset: -1)) })),
            ("moveSurfaceToNextPane", (RefusalStrings.screenHasNoOtherPane, { pane, _ in end(of: siblingPane(of: pane, offset: 1)) })),
            ("moveSurfaceToPaneLeft", toward(.left)), ("moveSurfaceToPaneRight", toward(.right)),
            ("moveSurfaceToPaneUp", toward(.up)), ("moveSurfaceToPaneDown", toward(.down)),
        ]
        // Move Tab to Pane Left/Right/Above/Below at the screen's edge makes that split (Move Tab to New Split), as a
        // person who asks to "move to right split" means: only a tab alone in its pane, with no pane that way, stays.
        let splits: [ActionID: String] = ["moveSurfaceToPaneLeft": "left", "moveSurfaceToPaneRight": "right", "moveSurfaceToPaneUp": "up", "moveSurfaceToPaneDown": "down"]
        for (id, (none, destination)) in moves {
            let split = splits[id]
            registry.bind(id, invoke: { invocation in
                guard let (pane, tab) = ctx.tab(invocation) else { return }
                guard let (target, index) = destination(pane, tab) else {
                    guard let split, pane.pane.tabs.count > 1 else { return ctx.refuseQuietly(none) }
                    var forwarded = invocation.onMachine(pane.daemon.machineID)
                    forwarded.target = ActionTargetRef(kind: .tab, id: pane.tab(tab)?.id ?? tab.rawValue)
                    forwarded.arguments["direction"] = .string(split)
                    _ = ctx.registry.perform("tab.moveToNewSplit", invocation: forwarded)
                    return
                }
                pane.move(tab, toPane: target, index: index)
            })
            ctx.setTargetReason(id) { invocation in
                ctx.tab(invocation).flatMap { pane, tab in destination(pane, tab) == nil && (split == nil || pane.pane.tabs.count < 2) ? none : nil }
            }
        }
    }

    /// `pane` with the index after its last tab.
    private static func end(of pane: PaneController?) -> (PaneController, Int)? { pane.map { ($0, $0.pane.tabs.count) } }

    /// The previous or next pane of `pane`'s screen in visual order, wrapping; nil when it is the only one.
    private static func siblingPane(of pane: PaneController, offset: Int) -> PaneController? {
        guard let content = pane.workspace, let order = content.layoutModel.screen(containing: pane.layoutPaneID)?.visualPanes,
              order.count > 1, let index = order.firstIndex(of: pane.layoutPaneID) else { return nil }
        return content.panes[order[(index + offset + order.count) % order.count]]
    }

    /// The pane next to `pane` in `direction`; nil at the screen's edge.
    private static func neighborPane(of pane: PaneController, _ direction: LayoutDirection) -> PaneController? {
        pane.workspace.flatMap { content in PaneHandlers.neighbor(of: pane.layoutPaneID, direction: direction, in: content).flatMap { content.panes[$0] } }
    }

    private static func bindMetadata(_ registry: ActionRegistry, _ ctx: AppActionContext) {
        registry.bind("renameTab", invoke: { invocation in
            if TabLifecycle.renameHidden(ctx, invocation, name: invocation["name"]?.stringValue) { return }
            guard let (pane, id) = ctx.tab(invocation) else { return }
            guard let name = invocation["name"]?.stringValue, !name.isEmpty else { return pane.rename(id) }
            guard let surface = pane.tab(id)?.surface ?? ctx.refuse(RefusalStrings.sessionLocalCannotRename) else { return }
            rename(surface, to: name, ctx: ctx, pane: pane)
        })
        registry.bind("palette.clearTabName", invoke: { invocation in
            if TabLifecycle.renameHidden(ctx, invocation, name: "") { return }
            guard let (pane, id) = ctx.tab(invocation) else { return }
            guard let surface = pane.tab(id)?.surface ?? ctx.refuse(RefusalStrings.sessionLocalHasNoName) else { return }
            rename(surface, to: nil, ctx: ctx, pane: pane)
        })
        registry.bind("palette.toggleTabPin", unavailable: ctx.needs(DaemonCapability.tabMetadata.rawValue), invoke: { invocation in
            let commands = PinCommands(context: ctx)
            if invocation.target?.kind == .tab || invocation["tab"]?.targetValue != nil {
                guard let (tab, pane) = ctx.daemonTab(invocation) else { return }
                // On one of several selected tabs, Pin pins them all unless all are pinned (Chrome's Pin Tabs).
                let strip = invocation.actsOnTabSelection ? ctx.services.paneController(for: pane)?.stripModel : nil
                let ids = strip?.actingTabs(for: StripTabID(tab.id)) ?? [StripTabID(tab.id)], pin = strip?.pinsAll(ids) ?? !tab.pinned
                return ids.forEach { commands.setTabPinned($0.rawValue, pinned: pin, origin: invocation.origin, machineID: invocation.targetMachineID) }
            }
            guard let (pane, id) = ctx.tab(invocation) else { return }
            guard let tab = pane.tab(id) ?? ctx.refuse(RefusalStrings.sessionLocalCannotPin) else { return }
            commands.setTabPinned(id.rawValue, pinned: !tab.pinned, origin: invocation.origin, machineID: invocation.targetMachineID)
        })
        // A tab only this app holds (an internal page, a session-only browser tab) has no daemon
        // record to pin: its menu has no Pin row, rather than one that refuses.
        ActionTargetVisibility.hide("palette.toggleTabPin", in: registry) { invocation in
            guard invocation.target?.kind == .tab, let id = invocation.target?.id else { return false }
            return id.hasPrefix(LocalBrowserTab.prefix) || id.hasPrefix(LocalPageTab.prefix)
        }
        // The tab menu reads Pin Tab or Unpin Tab for the right-clicked tab.
        ActionTargetTitles.set("palette.toggleTabPin", in: registry) { invocation in
            guard let id = invocation.target?.id, let (tab, _) = ctx.targetTab(id, invocation) else { return nil }
            return tab.pinned ? PinStrings.unpinTab : PinStrings.pinTab
        }
        PinnedPage.bind(registry, ctx: ctx)
        // Edit Source and Open as Page (u18051, u18462): a rendered page and its source in the code editor, one action apart.
        for (id, asText) in [("browser.editSource", true), ("file.openAsPage", false)] as [(ActionID, Bool)] {
            registry.bindEffect(id, effect: { switchView($0, ctx, asText: asText) })
            ActionTargetVisibility.hide(id, in: registry) { otherView($0, ctx, asText: asText) == nil }
        }
    }

    /// The file the targeted (else focused) tab's other view shows (``FileOpenKind/otherView(asText:editorFile:markdownFile:pageURL:)``).
    private static func otherView(_ invocation: ActionInvocation, _ ctx: AppActionContext, asText: Bool) -> (file: URL, machine: DaemonService, tab: String)? {
        let s = ctx.services
        guard let id = (invocation.target?.kind == .tab ? invocation.target?.id : nil) ?? s.windows.active?.focusedPane?.stripModel.selectedID?.rawValue else { return nil }
        let key = FilePageHandlers.providerKey(id, s)
        if let kind = FilePageKind.allCases.first(where: { $0.page == LocalPageTab.page(of: key) }) {
            guard let location = FilePageHandlers.service(kind, s).location(key),
                  location.machine.isLocal || FilePageKind.isMarkdown(location.file),
                  let file = FileOpenKind.otherView(asText: asText, editorFile: kind == .editor ? location.file : nil,
                                                   markdownFile: kind == .markdown ? location.file : nil, pageURL: nil) else { return nil }
            return (file, location.machine, id)
        }
        guard let file = FileOpenKind.otherView(asText: asText, editorFile: nil, markdownFile: nil,
                                                pageURL: ctx.targetTab(id, invocation)?.0.url ?? s.cache.existingBrowser(id)?.tab.state.url?.absoluteString) else { return nil }
        return (file, s.daemon, id)
    }

    private static func switchView(_ invocation: ActionInvocation, _ ctx: AppActionContext, asText: Bool) -> ActionEffect {
        guard let location = otherView(invocation, ctx, asText: asText) else { return .refused(FilePageStrings.notAFile) }
        // The source pane is the tab's own, found on its machine (#28731), as the menu row resolved it.
        let source = ctx.targetTab(location.tab, invocation).flatMap { ctx.services.paneController(for: $0.1) }
            ?? ctx.services.paneController(showingTab: location.tab) // an app-only tab (a Cloud file page) has no store record
        ctx.services.linkOpener.openFile(location.file, on: location.machine, from: source, asText: asText)
        return .done
    }

    /// Optimistic rename; an empty name clears it on the daemon.
    static func rename(_ surface: SurfaceID, to name: String?, ctx: AppActionContext, pane: PaneController) {
        let daemon = ctx.services.activeDaemon
        ctx.registry.track(Task {
            let ok = await daemon.intend("rename-surface", .renameTab(surface: surface, name: name)) { connection in
                try await connection.renameTab(surface, to: name ?? "")
            }
            if !ok { pane.resyncStrip() }
            return ok ? nil : "rename-surface failed (see the app log)"
        })
    }
}

extension TabLifecycle {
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
        if let owner = ctx.services.machines.studioDaemon, owner.store.tab(id: tab.id) === tab, let device = ctx.services.machines.studio(owner) {
            device.rename(tab: tab.id, to: name)
            return true
        }
        let surface = tab.surface
        ctx.send("rename-surface") { try await $0.renameTab(surface, to: name) }
        return true
    }
}
