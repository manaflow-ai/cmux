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

/// New terminal tab, new browser tab, and close tab for a shown pane (the
/// strip's optimistic path) or any daemon pane, so the CLI can act on a
/// workspace no window shows. Every daemon command is tracked
/// (`ActionRegistry.track`) for callers that await the effect.
enum TabLifecycle {
    static func newTerminal(_ ctx: AppActionContext, _ invocation: ActionInvocation, slot: NewTabSlot.Target? = nil) {
        #if DEBUG || CMUX_BENCH_HOOKS
        if NewTerminalTrace.shared.isArmed { NewTerminalTrace.shared.markAction() } // `debug.new_terminal_trace`
        #endif
        var invocation = invocation; invocation.opensTerminal = true // a terminal wherever the run goes: no split or column it reaches opens the New Tab page
        if fillsEmptyWorkspace(ctx, invocation, page: false) { return } // an empty workspace (an old one, its terminals lost) gets one, never a refusal
        let cwd = invocation["cwd"]?.stringValue; guard let focused = ctx.daemonPane(invocation), !CloudChatFocus.openOnCloud(.terminal, pane: focused, invocation: invocation, cwd: cwd, services: ctx.services) else { return }
        // `--keep`: the terminal outlives its tab (a background terminal made on purpose).
        let keep = invocation["keep"]?.boolValue == true ? true : nil
        let opensWorkspace = NewTerminalWorkspaceSetting.resolves(
            setting: ctx.services.settings?.snapshot.newTerminalOpensWorkspace ?? NewTerminalWorkspaceSetting.fallback,
            toggled: invocation["toggleWorkspace"]?.boolValue == true
        )
        if invocation.origin == .user, opensWorkspace, case let windows = ctx.services.windows,
           let windowID = ctx.activeWindow?.state.id {
            let daemon = ctx.services.daemon(for: focused)
            let selected = ctx.services.paneController(for: focused)?.selectedTab
            let start = cwd ?? NewTerminalStart.uninherited(.window, services: ctx.services, daemon: daemon, besides: selected)
                ?? NewTerminalStart.inherited(besides: selected, in: focused, services: ctx.services) ?? selected?.cwd ?? focused.tabs.first?.cwd
            ctx.registry.track(Task {
                _ = try? await windows.createWorkspace(WorkspaceSpawn(cwd: start, keep: keep == true), on: daemon, into: windowID)
                return nil
            })
            return
        }
        if openTerminalFromDock(ctx, invocation, pane: focused, cwd: cwd, keep: keep) { return }
        // `layout.newPanePlacement: split`: a new pane like New Pane (Auto Layout) (PanePlacementRouting).
        let pane: PaneModel
        switch PanePlacementRouting.route(ctx, invocation, from: focused, tiles: true) {
        case .tab(let target): pane = target
        case .split(let target, let direction):
            return PaneHandlers.split(ctx, PanePlacementRouting.aimed(invocation, at: target, on: ctx.services.daemon(for: target).machineID, from: ctx.services.paneController(for: focused)), direction: direction)
        }
        // Ghostty's `tab-inherit-working-directory = false`: the home folder (NewTerminalStart).
        let tabCwd = cwd ?? NewTerminalStart.uninherited(.tab, services: ctx.services, daemon: ctx.services.daemon(for: pane),
                                                          besides: ctx.services.paneController(for: pane)?.selectedTab)
        if let controller = ctx.services.paneController(for: pane) {
            // From the docked agent chat, a tab in the strip; a lone chat stays a tab in its pane (matching Shift-Cmd-L, #49625).
            // Its cwd is the explicit one, else the chat's, else nil for the daemon's resolver (NEW-TERMINAL-INHERITS-CWD).
            // The chat's folder here, not the daemon's: its resolver skips chats (the strip, the dock's respawn).
            let chatStart = tabCwd ?? NewTerminalStart.inherited(besides: controller.selectedTab, in: pane, services: ctx.services)
            let spawn = SpawnOptions(cwd: chatStart ?? NewTerminalStart.fallbackFolder(in: pane, on: ctx.services.daemon(for: pane)), size: controller.newTerminalSize, workspace: ctx.services.workspaceKey(of: pane), keep: keep)
            var target: PaneController? = controller
            if invocation.origin == .user, ChatColumnPlacement.resolve(from: controller, services: ctx.services) != .dockChat { target = ChatColumnPlacement.route(from: controller, respawn: .terminal(spawn), services: ctx.services) }
            // A pinned dock taking no tab (Home's before its `allow_tabs`, FC-1) refuses one: a column right of it (H1, H5).
            if let closed = target, closed.isClosedPinnedDockPane { return ChatColumnPlacement.openBesideDock(closed, respawn: .terminal(spawn), services: ctx.services) }
            // A script's tab aimed at Home's dock opens beside it (HomeDockOpens), in its slot or not.
            let homePlacement = target.map { HomeDockOpens.opensBeside($0.pane, services: ctx.services) } ?? false
            let placed = target.flatMap { HomeDockOpens.placing($0.pane, services: ctx.services, focus: true,
                                                                then: NewTabSlot.placing(target === controller ? slot : nil, services: ctx.services, then: nil)) }
            target?.newTerminalTab(cwd: target === controller ? tabCwd : chatStart, keep: keep, fromSelectedTab: true, daemonResolvesCwd: target !== controller,
                                   placementOwner: homePlacement, then: placed)
            return
        }
        let daemon = ctx.services.daemon(for: pane), store = daemon.store
        let handle = pane.handle, options = SpawnOptions(cwd: tabCwd ?? pane.tabs.first?.cwd ?? NewTerminalStart.fallbackFolder(in: pane, on: daemon), size: servicesSinglePaneTerminalSize(ctx.services), workspace: ctx.services.workspaceKey(of: pane), keep: keep)
        // Home's dock that no window shows opens nothing in itself either: the tab moves beside it, the focus kept; a dock taking no tab: a column right of it (as above).
        let beside = HomeDockOpens.opensBeside(pane, services: ctx.services), width = ctx.services.newColumnWidth(nextTo: pane)
        let closed = store.pinnedDock(holding: pane.handle)?.takesTabs == false
        ctx.send("new-tab") { connection in
            let target = try await store.daemonTarget(handle)
            if closed { _ = try await connection.newColumn(beside: target, left: false, width: width, options: options); return }
            let created = try await connection.newTab(in: target, options: options)
            if beside { _ = try await connection.moveTabToColumn(created.surface, target: .pane(target), keepFocus: true) }
        }
    }

    /// No pane named or focused, in an active workspace with none (still empty, or old with its terminals lost; never Home, HomeService's): its first tab through the
    /// shared first-tab owner (awaiting callers see the pane mount), the New Tab page when `page` and its daemon hosts it, else a terminal.
    static func fillsEmptyWorkspace(_ ctx: AppActionContext, _ invocation: ActionInvocation, page: Bool) -> Bool {
        guard ctx.services.windows.active?.focusedPane == nil, invocation.target == nil, !ctx.namesPane(invocation), let workspace = ctx.scope(invocation).workspace,
              !workspace.isAnyHome, workspace.screens.allSatisfy(\.panes.isEmpty), let key = workspace.key, let daemon = ctx.services.machines.daemon(forWorkspace: workspace.id), let connection = daemon.connection else { return false }
        let repair = ctx.services.machines.emptyWorkspaceRepair(daemon.machineID, local: ctx.services.emptyWorkspaces), services = ctx.services, cwd = invocation["cwd"]?.stringValue
        guard repair.states[key] == nil else { return true } // its first tab is in flight
        let page = page && services.agentTabs.opensFirstPage(on: daemon)
        ctx.registry.track(Task { @MainActor in
            do {
                _ = try await repair.fillFirstTab(key) {
                    if page { return try await services.agentTabs.openFirstPage(in: workspace, on: daemon, services: services) }
                    return try await connection.createTerminal(in: key, cwd: cwd ?? NewTerminalStart.defaultFolder(on: daemon), size: servicesSinglePaneTerminalSize(services)).surface
                }
                return nil
            } catch { return ActionWorkFailure("new terminal", mayHaveApplied: true, terminalMayAppear: true) }
        })
        return true
    }

    /// `newTab.default` (Cmd-T, the strip's +): a person always gets the New Tab page, where a terminal, browser or chat is
    /// picked; nothing is opened for them (Leo 2026-10-12). Scripts (CLI, MCP) get a tab of the kind of the pane's selected
    /// tab (`NewTabKind`), through the New Terminal Tab, New Browser Tab and New Agent Chat paths, so focus and options match
    /// them, and so does `newTab.ofKind` (New <Kind> Tab, `followsSetting` false). `inStrip` (New Horizontal Tab) is kept for
    /// its callers. `position` (New Tab After Current Tab, at Start, at End, New Tab to the Right) places the tab whatever the
    /// setting says: `tabs.newTabButtonPosition` for the strip's + (its `newTabButton` argument), else `tabs.newTabPosition`.
    static func newTabOfPaneKind(_ ctx: AppActionContext, _ invocation: ActionInvocation, followsSetting: Bool = true,
                                 inStrip: Bool = false, position: NewTabPosition? = nil) {
        // A named tab or pane that resolves to nothing is refused by the
        // lookup. Without one, a missing focused pane is not a refusal yet:
        // the active workspace may still be empty (below).
        let named = ctx.namesPane(invocation)
        guard let pane = named ? ctx.daemonPane(invocation) : ctx.services.windows.active?.focusedPane?.pane else {
            // A person gets the New Tab page, as on a pane (cx-hvc57); a script or remote, a terminal.
            if !named, !fillsEmptyWorkspace(ctx, invocation, page: invocation.origin == .user && followsSetting) { ctx.registry.refuse(MiscHandlerStrings.noPane) }
            return
        }
        let controller = ctx.services.paneController(for: pane)
        // The targeted tab (CLI `--tab`), else the pane's selected tab (an
        // empty pane has none and gets a terminal; never a refusal).
        let selectedID = invocation.target?.kind == .tab ? invocation.target?.id
            : controller.flatMap(current)
            ?? (pane.tabs.indices.contains(pane.defaultTabIndex) ? pane.tabs[pane.defaultTabIndex].id : nil)
        let tab = pane.tabs.first { $0.id == selectedID }
        let user = invocation.origin == .user
        // Agent tabs and pages count as a kind for the user only: a script's
        // `tab new` always gets a terminal or browser it can drive.
        let onAgentTab = user && controller != nil && (selectedID.map { ctx.services.agentTabs.isAgentTab($0, machine: controller?.daemon.machineID) } == true || tab?.agentSession != nil)
        // Cmd-T opens a tab in the current workspace, like a browser, also in a pane that hides its
        // tab bar (an agent chat alone): Lawrence decided 2026-10-11 (cx-04fy), replacing the
        // "follows the tab bar" rule of cx-xt5k. New Workspace (Cmd-N) opens one in a new workspace.
        // The kind is Rust's (cmux-window-rules `tabs::new_tab_kind`); agent tabs and the page live in a
        // shown pane whose daemon holds agent tabs.
        let facts = NewTabKind.facts(tab, id: selectedID, agent: onAgentTab, newTabPage: onAgentTab && selectedID.map { ctx.services.agentTabs.isNewTabPage($0, machine: controller?.daemon.machineID) } == true,
                                     user: user, followsSetting: followsSetting, canHostAgent: controller.map { ctx.services.agentTabs.canHost(on: $0.daemon) } ?? false,
                                     terminalFirst: ctx.services.settings?.snapshot.newTabTemplate == .terminal)
        // The position action's slot, else a person's setting (the +: `tabs.newTabButtonPosition`, else `tabs.newTabPosition`), else the end (NewTabSlot).
        let slot = NewTabSlot.target(current: tab, in: controller, pane: pane.tabs, explicit: position, user: user, setting: invocation[StripNewTab.button]?.boolValue == true
                                     ? ctx.services.settings?.snapshot.newTabButtonPosition ?? .buttonDefault : ctx.services.settings?.snapshot.newTabPosition)
        let kind = WindowRules().newTabKind(facts)?.kind ?? .terminal
        switch kind {
        case .terminal:
            newTerminal(ctx, invocation, slot: slot)
        case .browser(let engine):
            var invocation = invocation
            invocation.arguments["cwd"] = nil
            if let engine { invocation.arguments["engine"] = .string(engine) }
            newBrowser(ctx, invocation, slot: slot)
        case .agent, .page:
            // The docked agent chat gets no tools: a chat or page from it opens in the strip (ChatColumnPlacement),
            // except a person's New Tab page, which opens in the dock, the main pane (Leo 2026-10-30: "IF I'M
            // FOCUSED ON THE MAIN PANE OPEN IT THERE"). What is picked on it opens beside the chat (NewTabPage.replace).
            let asTab = kind == .agent && user && controller?.plusChatIsTab == true // Option-click on the +: a tab here (user 2026-11-12)
            if user, !asTab, let controller, !(kind == .page && ChatColumnPlacement.keepsNewTabPage(in: controller)) {
                // Nil: Home's pinned dock alone opened the page in a new column beside it.
                guard let strip = ChatColumnPlacement.route(from: controller, respawn: nil, services: ctx.services) else { return }
                if strip !== controller { return strip.newTabPage() }
            }
            let docks = !asTab && kind == .agent && controller.map { NewChatPlacement.resolve(from: $0) != .here } ?? false // bound for the chat dock: not moved
            let placed = NewTabSlot.placing(docks ? nil : slot, services: ctx.services, then: nil as (@MainActor (String) -> Void)?)
            _ = kind == .page ? controller?.newTabPage(then: placed) : controller?.newAgentTab(placed: !asTab, then: placed)
        }
    }

    /// `openBrowser.webkit` and `openBrowser.chromium`: `openBrowser` with a fixed engine.
    static func newBrowser(_ ctx: AppActionContext, _ invocation: ActionInvocation, engine: BrowserEngineTag) {
        var invocation = invocation
        invocation.arguments["engine"] = .string(engine.rawValue)
        newBrowser(ctx, invocation, slot: keySlot(ctx, invocation))
    }

    /// A person's new terminal or browser naming no pane (a key, the palette, the menu bar) goes where Cmd-T's does; a menu's
    /// named pane (the +'s) or a script's, the end (Leo 2026-11-07: "you make a new tab with the hotkeys, it opens up, like, subsequently").
    /// The pane's current tab for a new tab's slot: one it selects once listed (Ctrl-` then Cmd-T: after the terminal; a reopened tab), else the strip's selection.
    static func current(_ pane: PaneController) -> String? { pane.pendingSelect.listed(in: pane.pane.tabs) ?? pane.stripModel.selectedID?.rawValue }

    static func keySlot(_ ctx: AppActionContext, _ invocation: ActionInvocation) -> NewTabSlot.Target? {
        guard invocation.origin == .user, invocation.target == nil, !invocation.besideCaller, let pane = ctx.services.windows.active?.focusedPane else { return nil }
        return NewTabSlot.target(current: pane.pane.tabs.first { $0.id == current(pane) }, in: pane, pane: pane.pane.tabs, explicit: nil, user: true, setting: ctx.services.settings?.snapshot.newTabPosition)
    }

    /// Reopens a browser tab's page on the other engine in the same pane,
    /// then closes the original (engines are fixed per tab).
    static func reopen(_ ctx: AppActionContext, _ invocation: ActionInvocation, on engine: BrowserEngineTag) {
        guard let (pane, id) = ctx.tab(invocation) else { return }
        let tab = pane.tab(id)
        let chromiumReason = engine == .cef ? ctx.services.cache.browserTabs.cefUnavailableReason() : nil
        // The guards are Rust's (cmux-window-rules `tabs::reopen`).
        let facts = WindowRules.ReopenFacts(isBrowser: tab?.kind == .browser, current: tab?.browserEngine, target: engine.rawValue,
                                            proxied: engine == .webkit && tab.map { ctx.services.cache.pageRequests.staysOffThisMacLocalhost($0.id) } == true,
                                            chromiumUnavailable: chromiumReason != nil)
        guard let decision = WindowRules().reopen(facts), let tab else { return ctx.refuse(RefusalStrings.notABrowserTab) }
        switch (decision.decision, decision.reason) {
        case ("reopen", _): break
        case ("same", _): return
        case (_, "proxiedTabStaysInChromium"?): return ctx.refuse(RefusalStrings.proxiedTabStaysInChromium)
        case (_, "chromiumUnavailable"?): return ctx.refuse(chromiumReason ?? RefusalStrings.notABrowserTab)
        default: return ctx.refuse(RefusalStrings.notABrowserTab)
        }
        let live = ctx.services.cache.existingBrowser(tab.id)?.tab.state.url
        let url = live ?? tab.url.flatMap(URL.init(string:))
        pane.newBrowserTab(url: url, engine: engine.rawValue)
        pane.close([id])
    }

    /// `openBrowser` (`engine` optional: `browser.defaultEngine` when
    /// absent, see `BrowserEngineResolver`). An explicit Chromium request
    /// never silently becomes WebKit.
    static func newBrowser(_ ctx: AppActionContext, _ invocation: ActionInvocation, slot: NewTabSlot.Target? = nil) {
        var invocation = invocation
        let plan: BrowserOpenPlan
        switch BrowserOpenPlan.make(url: invocation["url"]?.stringValue, engine: invocation["engine"]?.stringValue,
                                    origin: invocation.origin) {
        case .refuse(let message): return ctx.refuse(message)
        case .open(let opened): plan = opened
        case .browserSettings:
            do { try ctx.services.settingsWindow.show(section: .browser, focus: invocation.allowsViewChange) } catch { ctx.refuse(String(describing: error)) }
            return
        case .passwordsPage:
            do { try ChromiumPageRouter.showPasswords(ctx.services, focus: invocation.allowsViewChange) } catch { ctx.refuse(String(describing: error)) }
            return
        }
        let url = plan.url
        let rawProfile = invocation["profile"]?.stringValue
        guard let profileRequest = AgentBrowserProfile.request(rawProfile) else {
            return ctx.refuse(MiscHandlerStrings.unknownBrowserProfile(rawProfile ?? ""))
        }
        if case .explicit(let id) = profileRequest, !ctx.services.browserProfiles.isKnown(id) {
            return ctx.refuse(MiscHandlerStrings.unknownBrowserProfile(id))
        }
        guard let invoked = ctx.daemonPane(invocation), !CloudChatFocus.openOnCloud(.browser, pane: invoked, invocation: invocation, namesPlace: plan.engine == BrowserEngineTag.webkit.rawValue, url: url, services: ctx.services) else { return }
        let engine = plan.engine
        if openBrowserFromDock(ctx, invocation, pane: invoked, url: url, engine: engine, profile: profileRequest) { return }
        // From the docked agent chat, a tab in the strip (ChatColumnPlacement); the header's Preview as an agent's. A lone chat's New Browser Tab (Shift-Cmd-L, menus, palette) stays a tab in its pane, never docks (#49625).
        let pane: PaneModel
        var docked = false
        if invocation.origin == .user, !invocation.besideCaller, let chat = ctx.services.paneController(for: invoked), ChatColumnPlacement.resolve(from: chat, services: ctx.services) != .dockChat {
            let respawn = chatRespawn(ctx, url: url, engine: engine, profile: profileRequest)
            if let target = ChatColumnPlacement.route(from: chat, respawn: respawn, services: ctx.services) {
                pane = target.pane
            } else {
                // A lone chat docked and left the browser in its pane.
                pane = invoked
                docked = true
            }
        } else if !invocation.besideCaller, let caller = invocation.callerTerminal, let from = ctx.services.paneController(for: invoked),
                  invoked.tabs.contains(where: { $0.id == invocation.target?.id && [$0.terminalID?.rawValue, $0.terminalResourceID?.rawValue].contains(caller) }) {
            // A CLI or MCP browser at its own terminal's tab goes where a Cmd-click's would (LinkOpenPlacement, Lawrence 2026-11-15): the pane on its right, else a new pane beside it (AgentBesidePlacement).
            let target = ctx.services.linkOpener.target(from: from, kind: .browser), id = from.layoutPaneID
            if case .pane(let right) = target, right != id, let shown = from.workspace?.panes[right] { pane = shown.pane } else { pane = invoked }
            if case .splitRight = target { invocation.newColumnBeside = true } else if case .newColumn = target { invocation.newColumnBeside = true }
            invocation.besideCaller = invocation.newColumnBeside
        } else {
            pane = invoked
        }
        if docked { return }
        let scripted = invocation.isScripted // an agent's tab (ActionInvocation.isScripted)
        let placement = WindowRules().browserPlacement(WindowRules.BrowserPlacementFacts(
            scripted: scripted, allowsViewChange: invocation.allowsViewChange,
            focusedHere: ctx.services.windows.active?.focusedPane?.pane.id == pane.id, besideCaller: invocation.besideCaller,
            newColumnBeside: invocation.newColumnBeside, opensInBackground: invocation.opensInBackground
        ))
        let cache: TabContentCache? = ctx.services.cache
        var agentTab: (@MainActor (SurfaceID) -> Void)?
        let homePlacement = !invocation.besideCaller && HomeDockOpens.opensBeside(pane, services: ctx.services)
        if placement?.agentDriven ?? scripted {
            let waitsForMove = invocation.besideCaller && invocation.newColumnBeside
            let leavingDock = homePlacement ? pane.id : nil
            let local = ctx.services.daemon(for: pane) === ctx.services.daemon
            agentTab = { @MainActor [weak cache, weak services = ctx.services, session = invocation.callerAgentSession] surface in
                cache?.markAgentDriven(surface: surface, session: session)
                if local, !waitsForMove, let services {
                    services.agentBrowserGroups.opened(surface, session: session, services: services, awayFrom: leavingDock)
                }
            }
        }
        let beside = invocation.besideCaller ? ctx.services.paneController(for: pane) : nil // An agent's tab beside its chat: selected there, or moved out (AgentBesidePlacement).
        if invocation.besideCaller {
            agentTab = AgentBesidePlacement.placed(invocation, pane: pane, controller: beside, services: ctx.services, then: agentTab)
            // In the column that is already there, right after the agent's own tab, else the selected one, not at the
            // strip's end (Leo, ask-9a479b69cf: "it'd be nice if you could literally open the tab right after your existing tab").
            if !invocation.newColumnBeside, !invocation.besideTakesFocus,
               let anchor = AgentBesidePlacement.anchor(in: pane.tabs, session: invocation.callerAgentSession,
                                                        sessions: cache?.agentMarks.sessions ?? [:], selected: beside?.selectedTab) {
                agentTab = NewTabSlot.placing(after: anchor, services: ctx.services, then: agentTab)
            }
        }
        let background = placement?.background ?? (scripted || invocation.opensInBackground)
        // A script's tab aimed at Home's dock opens beside it (HomeDockOpens); an agent's beside its chat by AgentBesidePlacement.
        if !invocation.besideCaller {
            agentTab = HomeDockOpens.placing(pane, services: ctx.services, focus: !background,
                                             target: url == nil ? .addressBar : .content, then: agentTab)
            if !homePlacement, slot == nil, let id = invocation.agentTabAnchorID, let anchor = pane.tabs.first(where: { $0.id == id }) { agentTab = NewTabSlot.placing(after: anchor, services: ctx.services, then: agentTab) } // right after its own tab (ActionInvocation.agentTabAnchorID)
        }
        switch profileRequest {
        case .cascade: break
        case .explicit(let id):
            return openInProfile(ctx, pane: pane, url: url, engine: engine, profile: id, background: background,
                                  placementOwner: homePlacement, then: agentTab)
        case .agent:
            let profiles = ctx.services.browserProfiles
            ctx.registry.track(Task { @MainActor in
                do {
                    let id = try await AgentBrowserProfile.ensure(profiles)
                    openInProfile(ctx, pane: pane, url: url, engine: engine, profile: id, background: background,
                                  placementOwner: homePlacement, then: agentTab)
                    return nil
                } catch {
                    return "agent-browser-profile: \(error)"
                }
            })
            return
        }
        // `layout.newPanePlacement: split` with `layout.tileBrowsers`: a person's browser opens as a tab in the pane Auto Layout
        // picks, then moves into its own pane (PanePlacementRouting). Only a person's browser tiles: `agentTab` is nil there.
        var opener = pane
        var then: (@MainActor (SurfaceID) -> Void)?
        if case .split(let target, let direction) = PanePlacementRouting.route(
            ctx, invocation, from: pane, tiles: PanePlacementRouting.browsersTile(ctx)
        ) {
            opener = target
            then = { @MainActor surface in PanePlacementRouting.moveToSplit(ctx, surface, of: target, direction: direction) }
        }
        if let beside {
            _ = beside.newBrowserTab(url: url, engine: engine, background: background, then: agentTab)
            return
        }
        // In its slot at once (NewTabSuccession), only once it opens in this pane (one routed elsewhere lands there as reported).
        if then == nil { then = NewTabSlot.placing(pane === invoked ? slot : nil, services: ctx.services, then: agentTab) }
        if let controller = ctx.services.paneController(for: opener) {
            // No URL given: a blank tab on the New Tab page, never an address the selected tab
            // shows (#37384: a terminal's or a chat's localhost link looked like the last closed tab
            // coming back). Only Reopen Closed Tab brings a closed tab's address back.
            controller.newBrowserTab(url: url, engine: engine, background: background, placementOwner: homePlacement, then: then)
            return
        }
        openOffscreen(ctx, pane: pane, url: url, engine: engine, profile: nil, then: agentTab)
    }

    /// The browser tab a lone agent chat leaves in its pane when it docks: a
    /// frontend tab on the resolved engine, else nil (the chat stays).
    private static func chatRespawn(_ ctx: AppActionContext, url: URL?, engine: String?,
                                    profile: AgentBrowserProfile.Request) -> SplitRespawn? {
        guard case let browserTabs = ctx.services.cache.browserTabs, browserTabs.isAvailable(on: ctx.services.daemon),
              browserTabs.refusal(for: url) == nil,
              case .open(let choice) = browserTabs.resolve(requested: engine, url: url) else { return nil }
        var profileID: String?
        if case .explicit(let id) = profile { profileID = id }
        return .browser(url: url?.absoluteString ?? ctx.services.newTabAddress(for: choice), engine: choice.engine, profileID: profileID)
    }

    /// A new browser tab in browser profile `profile` (openBrowser's
    /// `profile` argument). Without a URL it opens the new tab page rather
    /// than copying the selected tab, whose page belongs to another profile.
    private static func openInProfile(_ ctx: AppActionContext, pane: PaneModel, url: URL?, engine: String?, profile: String,
                                      background: Bool = false, placementOwner: Bool = false,
                                      then agentTab: (@MainActor (SurfaceID) -> Void)?) {
        if let controller = ctx.services.paneController(for: pane) {
            controller.newBrowserTab(url: url, engine: engine, background: background, profile: profile,
                                     placementOwner: placementOwner, then: agentTab)
            return
        }
        openOffscreen(ctx, pane: pane, url: url, engine: engine, profile: profile, then: agentTab)
    }

    /// A new browser tab (in `profile`, else the cascade's) in a pane that is not on screen.
    private static func openOffscreen(_ ctx: AppActionContext, pane: PaneModel, url: URL?, engine: String?, profile: String?,
                                      then agentTab: (@MainActor (SurfaceID) -> Void)?) {
        let browserTabs = ctx.services.cache.browserTabs
        if let refusal = browserTabs.refusal(in: pane) ?? browserTabs.refusal(for: url) { return ctx.refuse(refusal) }
        guard browserTabs.isAvailable(in: pane) else {
            return ctx.refuse(RefusalStrings.needsDaemonCapability(DaemonCapability.frontendBrowserTabs.rawValue))
        }
        let choice: BrowserEngineChoice
        switch browserTabs.resolve(requested: engine, url: url) {
        case .refuse(let reason): return ctx.refuse(BrowserTabService.message(reason))
        case .open(let resolved): choice = resolved
        }
        let address = url?.absoluteString ?? ctx.services.newTabAddress(for: choice)
        let logger = ctx.services.daemon.logger
        ctx.registry.track(Task {
            do {
                let surface = try await browserTabs.open(choice, in: pane, url: address, profile: profile)
                agentTab?(surface)
                return nil
            } catch {
                logger.error("new-frontend-browser-tab failed: \(String(describing: error), privacy: .public)")
                return "new-frontend-browser-tab: \(error)"
            }
        })
    }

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

extension TabLifecycle {
    /// Tools opened by a person from the chat dock are placed before Auto Layout: its strip is
    /// the right column, regardless of which strip pane was focused last or the tiling setting.
    /// The working directory comes from the chat, never from the terminal above the new split.
    static func openTerminalFromDock(_ ctx: AppActionContext, _ invocation: ActionInvocation, pane: PaneModel,
                                     cwd: String?, keep: Bool?) -> Bool {
        guard invocation.origin == .user, !invocation.besideCaller,
              let chat = ctx.services.paneController(for: pane) else { return false }
        let start = cwd ?? NewTerminalStart.uninherited(.tab, services: ctx.services, daemon: chat.daemon, besides: chat.selectedTab)
            ?? NewTerminalStart.inherited(besides: chat.selectedTab, in: pane, services: ctx.services)
        return ChatColumnPlacement.openTool(from: chat, services: ctx.services, kind: .terminal) { target, placed in
            guard target.daemon.connection != nil else { return false }
            let then = placed ?? NewTabSlot.placing(after: target.selectedTab, services: ctx.services, then: nil)
            target.newTerminalTab(cwd: start, keep: keep, daemonResolvesCwd: true, placementOwner: placed != nil, then: then)
            return true
        }
    }

    /// A browser uses the same serialized right-column open as a terminal. Preserve the requested
    /// profile; while a split is being made, its upper pane keeps
    /// showing its existing tab and the browser appears only after its move below lands.
    static func openBrowserFromDock(_ ctx: AppActionContext, _ invocation: ActionInvocation, pane: PaneModel,
                                    url: URL?, engine: String?, profile: AgentBrowserProfile.Request) -> Bool {
        guard invocation.origin == .user, !invocation.besideCaller,
              let chat = ctx.services.paneController(for: pane) else { return false }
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
