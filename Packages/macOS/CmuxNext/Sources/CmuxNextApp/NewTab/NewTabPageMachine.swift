import AppKit
import CmuxNextAgentPane
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDesign
import CmuxNextSettings
import Foundation

/// The machine a New Tab page opens on (cx-gaq9): the folder and home it shows
/// are that machine's, from its daemon's tree, never this Mac's when the tab
/// runs on an SSH or Cloud machine.
struct NewTabPageMachine {
    /// The page's folder: the selected tab's, else the first folder another tab of its
    /// workspace reports on that machine (a remote workspace's chat tab has none).
    let cwd: String?
    /// This Mac's home for a local tab; nil on another machine, whose home the app does not
    /// know, so a typed `~/path` is never read as a file on this Mac.
    let home: String?
    /// The project choices on another machine: the folders its workspaces' tabs report there;
    /// nil for this Mac (the page lists this Mac's projects). Never this Mac's folders (cx-k21v).
    let remoteFolders: [String]?

    /// `pane`: the pane the page opens in. With no selected tab (an empty pane) its machine
    /// decides: a pane of another machine uses its workspace's folder there, never this Mac's.
    @MainActor init(_ services: AppServices, selected: TabModel?, pane: PaneController? = nil) {
        guard let daemon = selected.map(services.machines.daemon(forTab:)) ?? pane?.daemon, !daemon.isLocal else {
            // Beside an agent chat, the chat's exact folder (it has no daemon folder).
            (cwd, home, remoteFolders) = (NewTerminalStart.inherited(besides: selected, in: pane?.pane ?? selected.flatMap { services.locateTab(model: $0)?.1 }, services: services) ?? selected?.cwd,
                                       NSHomeDirectory(), nil)
            return
        }
        let store = daemon.store
        let workspace = selected.flatMap { store.pane(containing: $0.surface) }.flatMap { store.workspace(containing: $0.handle) }
            ?? pane.flatMap { store.workspace(containing: $0.pane.handle) }
        (cwd, home, remoteFolders) = (selected?.cwd ?? workspace?.firstTabFolder, nil, store.tabFolders)
    }

    /// Reserves `NewTabOmnibarRow`'s toolbar height on a parked spare before its bar view attaches so the spare renders at its exact destination height (`parkedSize == rest.size`).
    @MainActor static func reserveOmnibarRowHeight(on view: AgentPaneView) {
        guard view.topBar.view == nil else { return }
        view.topBar.reserveHeight { [weak view] in
            NewTabOmnibarRow.toolbarRowHeight(scale: view?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2)
        }
    }
}

/// The New Tab page's omnibar row (``NewTabOmnibarRow``, a browser tab's own chrome) over the page, and the morph when a
/// pane goes between a New Tab page's row and a browser tab's (``OmnibarRowMorph``).
extension AgentPaneView {
    /// The omnibar row `view`, a pane's content, shows at its top: a New Tab page's, or a browser tab's chrome.
    static func omnibarRow(of view: NSView?) -> BrowserChromeView? {
        if let page = view as? AgentPaneView, page.showsToolbarRow, let row = page.topBar.view as? NewTabOmnibarRow { return row.chrome }
        return (view as? BrowserChromeView).flatMap { $0.showsToolbarRowAtTop ? $0 : nil }
    }

    /// A pane shows `content` as tab `key`: a New Tab page gets its row; the morph from `rowBefore`, run once the
    /// content is in the pane (skipped when animations are off so no redundant constraint flip or layout runs).
    static func showOmnibarRow(_ content: TabContent?, key: String?, after rowBefore: BrowserChromeView?, machine: String?,
                               services: AppServices) -> OmnibarRowMorph? {
        if case .agent(let page) = content, let key, page.model.newTab != nil { page.attachOmnibarRow(key: key, machine: machine, services: services) }
        guard let from = rowBefore, let to = omnibarRow(of: content?.view),
              MotionMove.spring(.move, in: Motion.overlays, window: from.window ?? to.window) != nil else { return nil }
        return OmnibarRowMorph(from: from, to: to)
    }

    /// Made once per page view (pre-attached on parked spares so first-show adoption neither builds
    /// a `BrowserChromeView` on the keypress nor changes the page area height); a spare page adopted
    /// by another tab, or moved to another machine's pane, follows its tab.
    func attachOmnibarRow(key: String, machine: String?, services: AppServices) {
        if let row = topBar.view as? NewTabOmnibarRow {
            (row.key, row.machine) = (key, machine)
            row.entry.state.profileBadge = key.isEmpty ? nil : services.cache.profileBadge?(key)
            row.findExtensions()
            return
        }
        weak var row: NewTabOmnibarRow?
        let actions = NewTabOmnibarRow.Actions(open: { [weak services] url, beside in
            guard let row, !row.key.isEmpty, let handler = services?.agentTabs.newTabPage(row.key, machine: row.machine)?.handler else { return }
            handler.open(row.key, AgentPaneOpenTab(kind: .browser, text: url.absoluteString, picked: true, beside: beside))
        }, focusPage: { [weak self] in
            if let self, window != nil { focusChat() }
        }, press: { [weak self] button, anchor in // the page's own menus: Browser Profile and More
            self?.presentNewTabToolbarMenu(button == .profile ? .profile : .more, anchor: anchor)
        }, extensions: { [weak services] in services?.cache.cef.extensionStore(for: .default) })
        let made = NewTabOmnibarRow(key: key, cardClip: self, suggestions: { services.cache.suggestionEngine(forPage: $0) },
                                    history: services.cache.history(for: .default), actions: actions)
        made.machine = machine
        made.entry.state.configureToolbar = { [weak services] buttons in
            buttons.pins = { [weak services] in services?.settings.map(BrowserToolbarButtonsSetting.current)?.pinned ?? BrowserToolbarButtonsSetting.fallback }
        }
        made.entry.state.profileBadge = key.isEmpty ? nil : services.cache.profileBadge?(key)
        row = made
        topBar.set(made, height: { [weak made] in made?.chrome.toolbarRowHeight ?? 0 }, focus: { [weak made] in made?.focusLocation() })
    }

    /// Clears the closed tab's identity when a New Tab page is recycled back to the spare pool.
    func clearOmnibarRowTab() {
        guard let row = topBar.view as? NewTabOmnibarRow else { return }
        row.key = ""
        row.machine = nil
        row.entry.state.profileBadge = nil
    }
}
