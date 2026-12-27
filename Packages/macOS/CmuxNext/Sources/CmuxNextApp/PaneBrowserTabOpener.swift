import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextPages
import CmuxNextRemoteLocalhostService
import CmuxNextTabs

/// Opens a browser tab in one pane: daemon-owned when supported, on the
/// engine `BrowserTabService.resolve` picks (an explicit engine, else
/// `browser.defaultEngine`, Chromium, with the WebKit fallback), else
/// session-local. The new tab is selected and focused when it lands; a
/// blank tab focuses its address bar so the user can type a URL.
/// `PaneController.newBrowserTab` is its entry point; a value is made per
/// request and holds its pane until the daemon's answer.
@MainActor
struct PaneBrowserTabOpener {
    let controller: PaneController

    /// `inherited` is a reopened or duplicated tab's engine or a popup
    /// opener's (falls back instead of refusing). `adopting` is a popup page
    /// the engine already created (`BrowserPageRequests`). `background` (a
    /// page's Cmd-click) creates the tab without selecting it. `profile` is
    /// an explicit browser profile (else the workspace's, the room's or
    /// `default`); `notice` shows on the new page; `then` runs with the new
    /// surface once the daemon made the tab. `opener` is the tab of the page
    /// that asked for it: the new tab goes next to it in Chrome's order
    /// (`BrowserTabOpeners`); without it the tab goes to the end.
    /// False when the tab is refused (no tab, no daemon request). A local file goes where
    /// `LocalFileHandoff` shows it (a tab's first load is not guarded): Markdown opens the markdown
    /// page unless the caller waits for the tab, and media Chromium cannot play opens in WebKit.
    /// `split` (LinkOpener's split right or below): the tab opens straight in a new split of this
    /// pane (``PaneBrowserTabSplit``) and `finished` runs with its surface, or nil when it was
    /// refused or closed first; `then` is not called. Only when ``opensInSplit`` holds.
    func open(url: URL?, engine requested: String?, inherited: String?, adopting child: (any BrowserTab)?, // perf-hot: 10ms new-tab (the key's turn of every new browser tab)
              background: Bool, profile: String?, notice: String?, opener: SurfaceID?,
              placementOwner: Bool = false, split: BrowserTabSplitRequest? = nil, then: (@MainActor (SurfaceID) -> Void)?) -> Bool {
        let services = controller.services
        var target = url
        // chrome://history and chrome://bookmarks open cmux's pages; chrome://settings opens Settings
        // and cmux://mac-screen the Mac Screen tab, and no browser tab (false, so a New Tab page that
        // asked stays in place).
        if child == nil, let typed = target {
            guard let routed = ChromiumPageRouter.routed(typed, services: services, focus: !background, in: controller) else { return false }
            target = routed
        }
        if child == nil, then == nil, split == nil, let url = target, services.viewers.openMarkdownHandoff(url, in: controller, focus: !background) {
            return true
        }
        // `browser.enabled` off: a web page goes to the default browser, a file to its app, a blank tab is refused.
        guard BrowserAvailability(enabled: services.cache.browserTabs.browserEnabled()).allows(target?.absoluteString) else {
            child?.close()
            if let target, target.isFileURL {
                LinkRouter.shared.openFile(target)
            } else if let target, ["http", "https"].contains(target.scheme?.lowercased() ?? "") {
                LinkRouter.shared.open(target, in: .system)
            } else {
                services.registry.refuse(MiscHandlerStrings.browserOff)
            }
            return false
        }
        let daemon = controller.daemon
        // A new tab in another machine's workspace runs on that machine
        // (cx-2cob, decided 2026-10-09): its record names the machine; the
        // page says when it is not ready and offers Open Locally Instead.
        // Classic sessions keep the machine record while their browser runtime is probed.
        let classicMachine = target == nil && services.machines.classicSession(daemon.machineID) != nil
        let placement = child == nil && inherited == nil
            ? BrowserPlacement.resolve(isLocal: daemon.isLocal, machine: daemon.machineID,
                                       hostAvailable: services.cache.browserTabs.browserHostAvailable(daemon.machineID),
                                       classic: classicMachine) : .local
        let url = placement.address(for: target)
        let onMachine = MachineBrowserRecord.matches(url)
        let requested = onMachine ? nil : requested ?? (child == nil && inherited == nil ? url.flatMap(FilePageOpener.tabEngine(for:)) : nil)
        let browserTabs = services.cache.browserTabs
        // Another machine that is not connected says so (cx-2cob).
        if route == .refuseNotConnected {
            child?.close()
            services.registry.refuse(RemoteStrings.browserMachineNotConnected(browserTabs.machineName(daemon)))
            return false
        }
        if route == .daemon {
            var choice: BrowserEngineChoice
            switch browserTabs.resolve(requested: requested, inherited: inherited, url: url) {
            case .refuse(let reason):
                services.registry.refuse(BrowserTabService.message(reason))
                return false
            case .open(let resolved): choice = resolved
            }
            if child != nil { choice = BrowserPageRequests.choice(adopting: child, inherited: inherited, browserTabs: browserTabs) }
            let pageRequests = services.cache.pageRequests
            let newTabAddress = services.newTabAddress(for: choice)
            let controller = controller, model = controller.pane
            // A caller-supplied callback is HomeDockOpens.placing (or another placement owner).
            // It starts the move and owns the OutboundTab hold; selecting here after that callback
            // begins would release the hold and briefly restore Home's strip.
            let callerOwnsHomePlacement = controller.isOpenPinnedDockPane && placementOwner
            // A tab for a new split (LinkOpener), or aimed at Home's dock alone (a column beside it, one commit):
            // made there, never shown in this pane first, and its `finished` ends the open's turn, so it goes first.
            let split = split ?? (child == nil && !background && opener == nil && !callerOwnsHomePlacement && opensBesideDockInSplit
                ? BrowserTabSplitRequest(direction: .right, finished: { (surface: SurfaceID?) in if let surface { then?(surface) } }) : nil)
            if let split, child == nil {
                openInSplit(split, choice: choice, address: url?.absoluteString ?? newTabAddress, focusesAddressBar: url == nil,
                            profile: profile, notice: notice)
                return true
            }
            // Home's pinned dock takes dragged tabs (`allow_tabs`, Leo 2026-10-21) but opens nothing in
            // itself (HomeDockOpens): a new browser tab aimed at it (History, Bookmarks, a URL from another
            // app, Split Browser, Duplicate Tab, a popup, the update card's Release Notes) is made there and
            // moves to a column on its right, as the daemon reroutes it for a dock closed to tabs. A caller's
            // `then` places it itself (LinkOpener, AgentBesidePlacement, a script's HomeDockOpens.placing).
            let beside = then == nil && controller.isOpenPinnedDockPane
            // Keep a Home-dock tab out of the dock strip until it lands beside the dock.
            let outbound = beside ? OutboundTab.begin(in: controller) : nil
            // Shown in this turn (openStandIn) for both foreground and background link opens; never aimed at Home's dock.
            if !beside, standInApplies(opener: opener, placementOwner: placementOwner) {
                let address = url?.absoluteString ?? (child == nil ? newTabAddress : BrowserNewTabPage.blankURL)
                openStandIn(choice, address: address, adopting: child, opener: opener, background: background,
                            focusesAddressBar: url == nil && child == nil && !background, profile: profile, notice: notice, then: then)
                return true
            }
            let linkOpener = services.linkOpener
            let intent = background || beside ? nil : controller.workspace?.beginFocusIntent()
            services.registry.track(Task {
                do {
                    // A new tab the user asked for opens the New Tab page; an
                    // adopted page (popup, extension tab) keeps its own.
                    let address = url?.absoluteString ?? (child == nil ? newTabAddress : BrowserNewTabPage.blankURL)
                    let surface = try await pageRequests.openers.open(opener, foreground: !background, in: model,
                                                                      browserTabs: browserTabs) { after in
                        try await browserTabs.open(choice, in: model, url: address, profile: profile, notice: notice,
                                                   activate: !background && !beside, after: after)
                    }
                    // A tab that stays here in the background loads now; one a placement moves (`beside`, `placementOwner`:
                    // opened in the background only until it lands) shows where it lands, as any shown tab.
                    let daemon = services.daemon(for: model), staysBehind = background && !beside && !placementOwner
                    if let child { pageRequests.adopt(child, surface: surface, on: daemon) } else if staysBehind { pageRequests.mountPage(on: surface, daemon: daemon) }
                    if beside {
                        linkOpener.moveBeside(surface, from: controller, focus: !background, target: url == nil ? .addressBar : .content,
                                              outbound: outbound)
                        return nil
                    }
                    then?(surface)
                    guard !background else { return nil }
                    if callerOwnsHomePlacement { return nil }
                    controller.selectWhenReported(surface: surface)
                    controller.workspace?.expectFocus(on: surface, target: url == nil ? .addressBar : .content, generation: intent)
                    return nil
                } catch {
                    outbound?.finish(moved: false)
                    if callerOwnsHomePlacement { OutboundTab.cancelLatest(in: controller) }
                    child?.close()
                    controller.daemon.logger.error("new-frontend-browser-tab failed: \(String(describing: error), privacy: .public)")
                    return "new-frontend-browser-tab: \(error)"
                }
            })
            return true
        }
        guard BrowserTabRoute.allowsSessionLocalTab(url: url, requested: requested) else {
            child?.close()
            services.registry.refuse(RefusalStrings.needsDaemonCapability(DaemonCapability.frontendBrowserTabs.rawValue))
            return false
        }
        child?.close()  // Session-local tabs are WebKit pages made on demand.
        // Home's pinned dock holds no tab of this Mac's (H1): it opens in the pane right of the dock,
        // and with the dock alone, where no daemon move can take an app-only tab, it is refused.
        var holder = controller
        if controller.isPinnedDockPane {
            guard case .pane(let id) = services.linkOpener.target(from: controller), id != controller.layoutPaneID,
                  let right = controller.workspace?.panes[id] else {
                services.registry.refuse(RefusalStrings.needsDaemonCapability(DaemonCapability.frontendBrowserTabs.rawValue))
                return false
            }
            holder = right
        }
        let local = LocalBrowserTab.make(url: url)
        // Another machine's workspace: the tab is this Mac's; its page says so.
        if !holder.daemon.isLocal, !onMachine {
            browserTabs.setNotice(notice ?? {
                let name = browserTabs.machineName(holder.daemon)
                return RemoteStrings.browserRunsOnThisMac(name, route: .thisMacInstead(name, .webKit))
            }(), forKey: local.id)
        }
        holder.state?.localBrowserTabs[holder.paneKey].append(local)
        holder.apply(holder.snapshot())
        if background { return true }
        if holder !== controller, let content = holder.workspace { PaneHandlers.focus(holder.layoutPaneID, in: content) }
        holder.select(StripTabID(local.id))
        if url == nil { holder.workspace?.focus.send(.focusTarget(.addressBar, source: .intent)) }
        return true
    }
}

// MARK: Split

extension PaneBrowserTabOpener {
    /// Whether a tab made here stays here: the pane's daemon keeps no browser tabs (a Classic Cloud machine), so the tab is
    /// this window's own and no daemon command can move it into a split or column.
    var makesUnmovableTab: Bool { route == .sessionLocal }
    private var route: BrowserTabRoute {
        let daemon = controller.daemon
        return .init(isLocal: daemon.isLocal, connected: daemon.connection != nil, servesTabs: controller.services.cache.browserTabs.isAvailable(in: controller.pane))
    }

    /// Whether a person's foreground browser tab of this pane can open straight in a new split of it
    /// (``BrowserTabSplitCommand``), so LinkOpener never makes it here and moves it: the pane's daemon
    /// makes its browser tabs and serves the split, and the pane is not Home's pinned dock.
    var opensInSplit: Bool { splits && !controller.isOpenPinnedDockPane }
    /// Home's dock alone (``DaemonStore/isLonePinnedDock(_:)``): a tab aimed at it opens beside it in one commit, as a new chat does (NewChatPlacement).
    var opensBesideDockInSplit: Bool { splits && controller.daemon.supports(DaemonCapability.pinnedDockAlone.rawValue) && controller.daemon.store.isLonePinnedDock(controller.pane.handle) }
    private var splits: Bool {
        let daemon = controller.daemon, tabs = controller.services.cache.browserTabs, pane = controller.pane
        // Not incognito: its record holds about:blank until the reply registers the URL, so a pane arriving first mounts a blank page.
        return route == .daemon && BrowserTabSplitCommand.isServed(by: daemon) && ActionRunScope.viewChangeAllowed() && !tabs.isIncognitoPane(pane)
    }

    /// The split and the tab's stand-in show now, with the chain's even sizing (as PaneHandlers.split),
    /// and one `new-frontend-browser-tab {pane, split}` makes the tab in the daemon's new pane, which
    /// takes the focus with its stand-in in the click's turn, and again on the daemon's tab once it is there (Leo 2026-11-03).
    private func openInSplit(_ split: BrowserTabSplitRequest, choice: BrowserEngineChoice, address: String, focusesAddressBar: Bool, // perf-hot: 10ms new-tab (the split shows in the click's turn)
                             profile: String?, notice: String?) {
        let controller = controller, cache = controller.services.cache, browserTabs = cache.browserTabs, model = controller.pane, machine = controller.daemon.machineID
        let intent = split.keepsFocus ? nil : controller.workspace?.beginFocusIntent(), command = BrowserTabSplitCommand(pane: model.handle, direction: split.direction, url: address, insertion: split.insertion, engine: controller.daemon.isLocal ? choice.engine.rawValue : nil, profile: browserTabs.resolveProfile(model, profile)) // with an engine its stand-in's page starts now, as openStandIn's
        let layout = controller.isPinnedDockPane ? nil : controller.workspace?.layoutModel // beside Home's dock it is a column: no even sizing
        let send = BenchSpans.measure("split.intend") { // an agent's split marks its new pane's pages agent-driven until the reply names its tab
            command.intendNow(on: controller.daemon, layout: layout, shown: controller.layoutPaneID, handOver: { standIn, made in if !(made.flatMap { controller.daemon.store.tab(surface: $0) }.map { cache.moveBrowser(standIn, to: $0) || cache.existingBrowser($0.id) != nil } ?? false) { cache.release(standIn) } }, minted: split.agentDriven ? { @MainActor in cache.markAgentDriven(pane: $0, machine: machine) } : nil,
                              settled: split.agentDriven ? { @MainActor in cache.settleAgentDriven(pane: $0, machine: machine, surface: $1) } : nil, shownStandIn: split.keepsFocus ? nil : { @MainActor in controller.workspace?.expectFocus(on: $0, target: focusesAddressBar ? .addressBar : .content, generation: intent) }) // focus in the click's turn, as openStandIn's
        }
        BenchSpans.measure("split.layout") { controller.workspace?.applyCurrent() } // the split draws in the click's frame
        let content = controller.workspace, previous = content?.pendingCreate
        let work: ActionWork = Task { _ = await previous?.value
            do {
                let made = try await send { try await browserTabs.open(choice, in: model, url: address, profile: profile, notice: notice, split: $0) }
                if let made, !split.keepsFocus { controller.workspace?.expectFocus(on: made, target: focusesAddressBar ? .addressBar : .content, generation: intent) }
                split.finished(made)
                return nil
            } catch {
                split.finished(nil)
                return ActionWorkFailure("new-frontend-browser-tab", error) // typed: a timeout stays a timeout
            }
        }; content?.pendingCreate = work; controller.services.registry.trackOrRefuse(work)
    }
}

// MARK: Stand-in

extension PaneBrowserTabOpener {
    /// A person's browser tab of this Mac's daemon in a normal window (foreground or background, with or without an adopted page or opener slot).
    private func standInApplies(opener: SurfaceID?, placementOwner: Bool) -> Bool {
        (opener.map { !ProvisionalTab.isProvisional(surface: $0) } ?? true) && !placementOwner && controller.daemon.isLocal
            && controller.daemon.connection != nil && ActionRunScope.viewChangeAllowed() && !controller.services.cache.browserTabs.isIncognitoPane(controller.pane)
    }

    /// Shows a browser tab in the input's frame (PL-cef-tab), in its Chrome opener slot when opened from a page,
    /// without waiting for the daemon reply; on reply `moveBrowser` transfers its live page, chrome and cell in place.
    private func openStandIn(_ choice: BrowserEngineChoice, address: String, adopting child: (any BrowserTab)?, opener: SurfaceID?, // perf-hot: 10ms new-tab
                             background: Bool, focusesAddressBar: Bool, profile: String?, notice: String?, then: (@MainActor (SurfaceID) -> Void)?) {
        let controller = controller, services = controller.services, cache = services.cache, model = controller.pane, pageRequests = cache.pageRequests
        let provisional = ProvisionalTab(), standInAfter = opener.map { pageRequests.openers.standInSlot(after: $0, foreground: !background, provisional: provisional.surface, in: model) }
        let command = NewBrowserTabCommand(pane: model.handle, url: address, engine: choice.engine.rawValue, profile: cache.browserTabs.resolveProfile(model, profile),
                                           after: standInAfter, title: child?.state.title)
        let intent = background ? nil : controller.workspace?.beginFocusIntent(), window = controller.view.window
        let pending = BenchSpans.measure("browserTab.intend") { command.intendNow(on: controller.daemon, provisional: provisional) }
        if let child { cache.install(child, for: pending.tab) } else if background { pageRequests.mountPage(on: pending.surface, daemon: controller.daemon) }
        let keys = background ? nil : services.keyRouter.creationInputCoordinator.begin(in: window, generation: intent, tab: pending.tab, typesIntoTab: false)
        if background {
            controller.apply(controller.snapshot()); if controller.view.stripView.window != nil { controller.view.stripView.syncFromModel() }
        } else {
            CATransaction.begin(); CATransaction.setDisableActions(true); controller.selectWhenReported(surface: pending.surface); CATransaction.commit()
            if focusesAddressBar { controller.workspace?.expectFocus(on: pending.surface, target: .addressBar, generation: intent) }
        }
        services.registry.track(Task {
            var landed = false; defer { if let keys { services.keyRouter.creationInputCoordinator.resolve(keys, landed: landed, in: window) } }
            do {
                var moved = false
                let surface = try await pageRequests.openers.open(opener, foreground: !background, in: model, browserTabs: cache.browserTabs, replacing: provisional.surface) { after in
                    try await pending.send({ try await cache.browserTabs.open(choice, in: model, url: address, profile: profile, notice: notice, activate: !background, after: after) }) { surface in
                        if let tab = controller.daemon.store.tab(surface: surface) { moved = cache.moveBrowser(pending.tab, to: tab) }
                    }
                }
                if !moved { if let child { pageRequests.adopt(child, surface: surface, on: controller.daemon) } else if background { pageRequests.mountPage(on: surface, daemon: controller.daemon) } }
                let target = controller.successor ?? controller, selected = target.stripModel.selectedID?.rawValue
                if !background { controller.workspace?.expectFocus(on: surface, target: focusesAddressBar ? .addressBar : .content, generation: intent) }
                if selected == pending.tab || (!background && (selected == nil || target.pendingSelect.surface == pending.surface)) { controller.selectWhenReported(surface: surface) }
                landed = true; then?(surface); return nil
            } catch {
                if !(error is NewBrowserTabCancelled) { pending.reject() }
                if opener != nil { pageRequests.openers.forgetStandIn(provisional.surface) }
                cache.release(pending.tab)
                if error is NewBrowserTabCancelled { return nil }
                controller.daemon.logger.error("new-frontend-browser-tab failed: \(String(describing: error), privacy: .public)")
                return "new-frontend-browser-tab: \(error)"
            }
        })
    }
}

extension PaneBrowserTabOpener {
    /// Selects the tab of `window` that shows `url` already, in any pane of the workspace it shows or of those it keeps
    /// mounted (that workspace comes back first); false when none does.
    static func reveal(_ url: URL, in window: WindowController?, services: AppServices) -> Bool {
        let shows: (LocalBrowserTab) -> Bool = { services.cache.existingBrowser($0.id)?.tab.state.url.map { BrowserTabMatch.samePage($0, url) } ?? false }
        guard let window else { return false }
        for content in window.mountedContents {
            for pane in content.panes.values {
                guard let id = pane.state?.localBrowserTabs[pane.paneKey].first(where: shows)?.id ?? services.linkOpener.browserTab(showing: url, in: pane)?.id else { continue }
                if content.isParked {
                    services.windows.show(workspaceID: content.workspace.id, in: window.state, from: .thisWindow)
                    guard window.content === content else { return false }
                }
                pane.select(StripTabID(id)); pane.focusContent()
                return true
            }
        }
        return false
    }
}
