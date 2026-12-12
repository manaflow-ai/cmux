import AppKit
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextBrowserTabs
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextMacScreen
import CmuxNextSettings
import CmuxNextTabs
import Foundation

/// The machine a New Tab page opens on (cx-gaq9): folder, home, and project choices come from that machine's daemon.
struct NewTabPageMachine {
    let cwd: String?, home: String?, remoteFolders: [String]? // home: nil on another machine; remoteFolders: nil on this Mac (cx-k21v)
    @MainActor init(_ services: AppServices, selected: TabModel?, pane: PaneController? = nil) {
        let own = selected.map(services.machines.daemon(forTab:)) ?? pane?.daemon; if let own, case .machine(let machine, _, let folder) = services.remoteTerminals.origin(of: selected, home: own), !machine.daemon.isLocal { (cwd, home, remoteFolders) = (folder, nil, machine.daemon.store.tabFolders); return }; guard let daemon = own, !daemon.isLocal else { // a host's tab in a workspace of This Mac (a reference, D3): that host's page, never This Mac's folder (rs-int-17 run 10, T9)
            (cwd, home, remoteFolders) = (NewTerminalStart.inherited(besides: selected, in: pane?.pane ?? selected.flatMap { services.locateTab(model: $0)?.1 }, services: services) ?? selected?.cwd, NSHomeDirectory(), nil); return
        }
        let store = daemon.store, workspace = selected.flatMap { store.pane(containing: $0.surface) }.flatMap { store.workspace(containing: $0.handle) } ?? pane.flatMap { store.workspace(containing: $0.pane.handle) }
        (cwd, home, remoteFolders) = (selected?.cwd ?? workspace?.firstTabFolder, nil, store.tabFolders)
    }
    /// Reserves `NewTabOmnibarRow`'s toolbar height on a parked spare so adoption matches destination height (`parkedSize == rest.size`).
    @MainActor static func reserveOmnibarRowHeight(on view: AgentPaneView) {
        guard view.topBar.view == nil else { return }
        view.topBar.reserveHeight { [weak view] in NewTabOmnibarRow.toolbarRowHeight(scale: view?.window?.backingScaleFactor ?? WindowlessScale.current ?? 2) }
    }
}

/// The New Tab page's omnibar row (`NewTabOmnibarRow`) and morph between New Tab and browser chrome (`OmnibarRowMorph`).
extension AgentPaneView {
    static func omnibarRow(of view: NSView?) -> BrowserChromeView? {
        if let page = view as? AgentPaneView, page.showsToolbarRow, let row = page.topBar.view as? NewTabOmnibarRow { return row.chrome }
        return (view as? BrowserChromeView).flatMap { $0.showsToolbarRowAtTop ? $0 : nil }
    }

    static func showOmnibarRow(_ content: TabContent?, key: String?, after rowBefore: BrowserChromeView?, machine: String?, services: AppServices) -> OmnibarRowMorph? {
        if case .agent(let page) = content, let key, page.model.newTab != nil, (page.topBar.view as? NewTabOmnibarRow).map({ $0.key != key || $0.machine != machine }) ?? true { page.attachOmnibarRow(key: key, machine: machine, services: services) }
        guard let from = rowBefore, let to = omnibarRow(of: content?.view), MotionMove.spring(.move, in: Motion.overlays, window: from.window ?? to.window) != nil else { return nil }
        return OmnibarRowMorph(from: from, to: to)
    }

    /// Made once per page view (pre-attached on parked spares); follows its tab when adopted or moved across machines.
    func attachOmnibarRow(key: String, machine: String?, services: AppServices) {
        if let row = topBar.view as? NewTabOmnibarRow {
            let store = services.agentTabs; store.newTabOmnibars.rebind(row, to: key, machine: machine, incoming: store.tabKey(key, machine: machine), resolvePrevious: { store.tabKey($0, machine: $1) }, afterRebind: { $0.entry.state.profileBadge = key.isEmpty ? nil : services.cache.profileBadge?(key); $0.findExtensions() }); return
        }
        weak var row: NewTabOmnibarRow?
        let actions = NewTabOmnibarRow.Actions(open: { [weak services] url, disposition in
            guard let row, !row.key.isEmpty, let services else { return }
            if disposition == .currentTab { services.agentTabs.newTabPage(row.key, machine: row.machine)?.handler.open(row.key, AgentPaneOpenTab(kind: .browser, text: url.absoluteString, picked: true)) }
            else { NewTabPage.openOmnibar(url, disposition: disposition, from: row.key, machine: row.machine, services: services) }
        }, focusPage: { [weak self] in if let self, window != nil { focusChat() } },
           press: { [weak self] button, anchor in self?.presentNewTabToolbarMenu(button == .profile ? .profile : .more, anchor: anchor) },
           extensions: { [weak services] in services?.cache.cef.extensionStore(for: .default) })
        let made = NewTabOmnibarRow(key: key, cardClip: self, suggestions: { services.cache.suggestionEngine(forPage: $0) }, history: services.cache.history(for: .default), actions: actions)
        made.machine = machine; made.entry.state.configureToolbar = { [weak services] buttons in buttons.pins = { [weak services] in services?.settings.map(BrowserToolbarButtonsSetting.current)?.pinned ?? BrowserToolbarButtonsSetting.fallback } }
        made.entry.state.profileBadge = key.isEmpty ? nil : services.cache.profileBadge?(key); if !key.isEmpty { services.agentTabs.newTabOmnibars.restoreIfSaved(made, for: services.agentTabs.tabKey(key, machine: machine)) }
        row = made; topBar.set(made, height: { [weak made] in made?.chrome.toolbarRowHeight ?? 0 }, focus: { [weak made] in made?.focusLocation() }, onHide: { [weak made] resign in _ = made?.saveAndEndEditingForTabSwitch(resignKeyboard: resign) })
    }

    func clearOmnibarRowTab() {
        guard let row = topBar.view as? NewTabOmnibarRow else { return }; row.resetOmnibarState(); (row.key, row.machine, row.entry.state.profileBadge) = ("", nil, nil)
    }
}

extension NewTabPage {
    @discardableResult static func dismissOmnibarEditing(in view: NSView?, closingOnto next: BrowserEntry? = nil) -> Bool { // `next`: the tab shown next when the leaving one closed; true: a blank tab's suggestion card stays for it (`BrowserChromeView.endOmnibarEditing`)
        if let chrome = view as? BrowserChromeView { return chrome.endOmnibarEditing(closingOnto: next) } else if let agent = view as? AgentPaneView, let row = agent.topBar.view as? NewTabOmnibarRow { _ = row.saveAndEndEditingForTabSwitch() } else if let page = view as? InternalPageView, let bar = page.topBar as? MarkdownOmnibarBar { _ = bar.toolbar.addressBar.endEditingForTabSwitch() }; return false
    }
    static func makeOwnOmnibarRow(in pane: PaneController) -> NewTabOmnibarRow {
        let row = NewTabOmnibarRow.paneField(key: pane.currentTabKey ?? "pane-field-\(pane.paneKey)", cardClip: pane.view, suggestions: { [weak pane] in pane?.services.cache.suggestionEngine(forPage: $0) ?? OmniboxSuggestionEngine() }, history: pane.services.cache.history(for: .default), open: { [weak pane] url, disposition in if let pane { openOmnibarURL(url, disposition: disposition, in: pane, opener: pane.selectedTab?.surface) } }, focusPage: { [weak pane] in pane?.focusContent() }); pane.view.ownOmnibars.bindNewRow(row, to: pane.currentTabKey); return row
    }
    static func hideOwnOmnibarRow(_ row: PaneTabRowFieldRow.OwnRow, in pane: PaneController) { if let own = row as? NewTabOmnibarRow { pane.view.ownOmnibars.hide(row: own, currentTabKey: pane.currentTabKey, isTabLive: { isOwnTabLive($0, in: pane) }, deferKeyboardResign: true) } }
    static func syncOwnOmnibar(from leaving: String?, to next: String?, in pane: PaneController) { let own = pane.view.rowField.ownRow as? NewTabOmnibarRow; guard own != nil || pane.view.ownOmnibars.hasSavedStates else { pane.view.ownOmnibars.noteTab(next); return }; let standsIn = leaving.flatMap { l in next.map { pane.daemon.store.creations.replacement(ofStandIn: l, in: pane.pane)?.id == $0 } } ?? false; pane.view.ownOmnibars.switchTab(from: leaving, to: next, standsInForNext: standsIn, isTabLive: { isOwnTabLive($0, in: pane) }, row: own) }
    static func suspendOmnibars(in pane: PaneController) { if let own = pane.view.rowField.shownOwnRow as? NewTabOmnibarRow { pane.view.ownOmnibars.hide(row: own, currentTabKey: pane.currentTabKey, isTabLive: { isOwnTabLive($0, in: pane) }) }; dismissOmnibarEditing(in: pane.view.content) }
    private static func isOwnTabLive(_ key: String, in pane: PaneController) -> Bool { pane.pane.tabs.contains { $0.id == key } || pane.stripModel.tabs.contains { $0.id.rawValue == key } }
    static func activeOmnibar(in pane: PaneController?) -> AddressBarView? {
        guard let pane else { return nil }
        if case .browser(let entry) = pane.currentContent { return entry.chrome?.addressBar }
        if case .agent(let page) = pane.currentContent, let row = page.topBar.view as? NewTabOmnibarRow { return row.chrome.addressBar }
        if case .page(let view) = pane.currentContent, let bar = view.topBar as? MarkdownOmnibarBar { return bar.toolbar.addressBar }
        return (pane.view.rowField.shownOwnRow as? NewTabOmnibarRow)?.chrome.addressBar
    }
    static func editingOmnibar(in content: WorkspaceContentController?) -> AddressBarView? {
        if let bar = activeOmnibar(in: content?.focusedPane), bar.editsAsFirstResponder { return bar }
        return content?.panes.values.lazy.compactMap(activeOmnibar(in:)).first(where: \.editsAsFirstResponder)
    }
    static func refusesPairingLink(_ url: URL, services: AppServices) -> Bool {
        guard let refusal = MacScreenPages.pairingLinkRefusal(for: url.absoluteString) else { return false }; services.registry.refuse(refusal); return true
    }
    static func openOmnibar(_ url: URL, disposition: OmnibarDisposition, from key: String, machine: String?, services: AppServices) {
        guard !refusesPairingLink(url, services: services) else { return }
        if ChromiumPageRoute(url) == .passwordsPage { try? ChromiumPageRouter.showPasswords(services, focus: disposition != .newBackgroundTab); return }
        guard let pane = Self.hosting(key, services, onMachine: machine ?? "local") ?? services.paneController(showingTab: key) else { return }
        if let cloud = services.agentTabs.cloudPageOrigins[key], Self.opensOnCloud(AgentPaneOpenTab(kind: .browser, text: url.absoluteString, picked: true), chat: cloud, in: pane, services: services, close: {}) { return }
        openOmnibarURL(url, disposition: disposition, in: pane, opener: pane.pane.tabs.first(where: { $0.id == key })?.surface)
    }
    static func openOmnibarURL(_ url: URL, disposition: OmnibarDisposition, in pane: PaneController, opener: SurfaceID? = nil) {
        let services = pane.services; guard !refusesPairingLink(url, services: services) else { return }
        if ChromiumPageRoute(url) == .passwordsPage { try? ChromiumPageRouter.showPasswords(services, focus: disposition != .newBackgroundTab); return }
        if disposition == .newWindow { return openInNewWindow(url, from: pane, opener: opener) }
        _ = pane.newBrowserTab(url: url, engine: BrowserEngineTag.engine(for: url), background: disposition == .newBackgroundTab, opener: opener)
    }
    static func openInNewWindow(_ url: URL, from pane: PaneController, opener: SurfaceID? = nil) {
        let services = pane.services, browserTabs = services.cache.browserTabs, daemon = pane.daemon; guard !refusesPairingLink(url, services: services) else { return }
        if ChromiumPageRoute(url) == .passwordsPage { try? ChromiumPageRouter.showPasswords(services, focus: true); return }
        guard let routed = ChromiumPageRouter.routed(url, services: services, focus: true, in: pane) else { return }
        if services.viewers.openMarkdownHandoff(routed, in: pane, focus: true) { return }
        let engine = BrowserEngineTag.engine(for: routed) ?? FilePageOpener.tabEngine(for: routed), bound = pane.selectedTab.map { services.remoteLocalhost.boundMachine(ofTab: $0.id) != nil } ?? false
        guard !bound, BrowserAvailability(enabled: browserTabs.browserEnabled()).allows(routed.absoluteString), browserTabs.isAvailable(on: daemon), daemon === services.activeDaemon,
              !browserTabs.isIncognitoPane(pane.pane), case .open(let choice) = browserTabs.resolve(requested: engine, inherited: nil, url: routed) else { _ = pane.newBrowserTab(url: routed, engine: engine, background: false, opener: opener); return }
        WorkspaceHandlers.show(.browser(WorkspaceFirstBrowserTab(url: routed.absoluteString, engine: choice.engine, profileID: browserTabs.resolveProfile(pane.pane, nil))) { _, created in await browserTabs.opened(choice, created.surface, on: daemon) }, services: services, newWindow: true)
    }
}

extension NewTabPage {
    /// Page `key`'s pick that opens off its pane's computer: on a Cloud v2 chat's machine (``opensOnCloud``), or a
    /// terminal on the machine of the remote-terminal tab `source` the page opened beside (remote-spaces-DESIGN.md D3).
    @MainActor static func opensOffPane(_ key: String, _ request: AgentPaneOpenTab, cloud: AgentTabKey?, besides source: TabModel?, in pane: PaneController) -> Bool {
        if let cloud, opensOnCloud(request, chat: cloud, in: pane, services: pane.services, close: closingPage(key, in: pane)) { return true }
        return pane.services.remoteTerminals.openFromPage(key, request: request, besides: source, in: pane)
    }
}
