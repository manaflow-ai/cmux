import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextOnboarding
import CmuxNextPalette
import CmuxNextSettings
import CmuxNextTabs
import Foundation

/// What a new tab page does with the user's choice. The page is an agent
/// tab (it shows recent acpmux sessions and becomes a chat in place); a
/// terminal or browser choice replaces it with a tab of that kind.
struct NewTabPageHandler {
    /// `(page tab, request)`: a terminal runs or types the text (in its
    /// folder when the page picked one), a browser opens it as an address
    /// or searches it.
    var open: (String, AgentPaneOpenTab) -> Void
    var inputReady: (String, String) -> Void = { _, _ in }
    /// `(page tab, text)`: what `!` typed so far, for the terminal being made.
    var typeAhead: (String, String) -> Void = { _, _ in }
    /// The agent the screen picked, and the model picked on it, remembered on this Mac.
    var remember: (AgentPaneRememberedPick) -> Void = { _ in }
    /// The page's style switch picked a template (`tabs.newTabTemplate`).
    var edit: (AgentPaneNewTabEdit) -> Void = { _ in }
    /// The location bar picked an open tab or workspace.
    var jump: (AgentPaneJumpTarget, String) -> Void
    var editShortcut: (AgentPaneTabKind) -> Void
    /// The project picker fallback, resolved only when the user chooses Browse….
    var browseProject: () async -> String? = { nil }
    /// Returns recent projects, optionally filtered by the picker's query.
    var listProjects: (String?) async -> [String] = { _ in [] }
    /// `(id, shown title)`: runs a host-owned action advertised by the omnibar, when the palette still lists it under the title the page's list has.
    var action: (String, String) -> Void = { _, _ in }
    /// `(page tab)`: asked at the make of the page's view, after its tab's key: it asks for the palette's actions (a page with no view takes no kept list) and gives the bar's lists of now; nil keeps the page's own.
    var listsAtViewMake: (String) -> NewTabPlaces.Lists? = { _ in nil }
    /// `(page tab)`: supplies host data for opening native New Tab omnibar menus (Extensions, Browser Profile, More).
    var toolbarMenu: (String) -> AgentPaneNewTabToolbarMenuContext? = { _ in nil }
}

enum NewTabPage {
    static let action: ActionID = "newTab.page"
    /// Focus Location Bar (⌘L): the one place to type a URL, a command (`!`) or a question (`?`).
    static let focusLocation: ActionID = "focusLocation"

    /// Each kind's New action; the page shows their chords and edits them.
    static let newActions: [AgentPaneTabKind: ActionID] = [
        .terminal: "newSurface", .browser: "openBrowser", .agent: "palette.newAgentChat",
    ]

    /// The page's initially selected kind: Agent chat, ready for the first prompt.
    static func kind(selectedID: String?, selectedKind: TabKind?) -> AgentPaneTabKind { .agent }

    /// The bar's suggestions: the open tabs and other workspaces a jump lands somewhere real on
    /// (``NewTabPlaces``), the open tabs' folders (the current one first),
    /// and recent pages, newest first.
    static func omnibar(_ services: AppServices, excluding selectedID: String?, paletteActions: Bool = true) -> AgentPaneOmnibar {
        let (tabs, workspaces, folders) = places(services, excluding: selectedID)
        let history = services.cache.history(for: .default).entries.prefix(AgentPaneOmnibar.maximumEntries).map { AgentPaneOmnibar.Page(url: $0.url.absoluteString, title: $0.title, icon: services.faviconURL(services.siteFavicon($0.url, profile: .default))) }
        let bookmarks = services.bookmarks.tree(BrowserProfileRecord.defaultID).bookmarks.prefix(AgentPaneOmnibar.maximumEntries).compactMap { b in b.url.map { AgentPaneOmnibar.Page(url: $0.absoluteString, title: b.displayTitle, icon: services.faviconURL(services.bookmarks.favicon(of: b, profile: BrowserProfileRecord.defaultID, fetching: true))) } }
        let commands = services.history.commands.entries().prefix(AgentPaneOmnibar.maximumEntries).compactMap(\.title)
        // Every Commands palette (Cmd-Shift-P) action, from the palette's own rows (one source).
        let actions = paletteActions ? Self.paletteActions(services) : []
        return AgentPaneOmnibar(
            tabs: tabs, workspaces: workspaces, folders: folders, projects: folders, actions: actions, commands: Array(commands), history: Array(history), bookmarks: Array(bookmarks),
            uses: pickHistory(services),
            profiles: services.browserProfiles.ordered.map { .init(id: $0.id, name: $0.name, color: $0.color) }
        )
    }

    /// The Commands palette's pick history for the kinds of rows the bar lists (tabs, workspaces, actions), by usage
    /// key: one history for both, so a pick in either ranks the row in both (cmuxterm-hq lenses slack-firefox-frecency.md).
    static func pickHistory(_ services: AppServices) -> [String: Double] { AgentPaneOmnibar.uses(of: services.palette.model) }

    /// Every Commands palette (Cmd-Shift-P) action as the bar lists it, from the palette's own rows.
    static func paletteActions(_ services: AppServices) -> [AgentPaneOmnibar.Action] {
        BenchSpans.measure("newTab.paletteActions") { services.palette.commandEntries().filter { AgentPaneOmnibar.Action.pageMayRun($0.id.rawValue) }.map(AgentPaneOmnibar.Action.init(paletteEntry:)) }
    }

    /// The bar's places from the rows that the places feed keeps (a page's open maps no workspace), with
    /// each listed row's icon read here, as the strip draws it (a kept row has none); before the feed's
    /// first rows, from one walk of every machine's workspaces. `current` is the workspace the page's window shows (the active
    /// window's when nil). The web page lists the first rows of each list only; the native page ranks every row itself, so it
    /// gets them all.
    static func places(_ services: AppServices, excluding selectedID: String?, current: String? = nil)
        -> (tabs: [AgentPaneOmnibar.Tab], workspaces: [AgentPaneOmnibar.Workspace], folders: [String]) {
        let current = current ?? services.windows.active?.state.workspaceID
        let limit = services.settings?.snapshot.nativeNewTabPage == true ? nil : AgentPaneOmnibar.maximumEntries
        return services.newTabPlaces.places(current: current, excluding: selectedID, limit: limit, icon: { machine, id in
            // The row's own machine, also while its feature is off: the walk gave each listed row its own tab's icon.
            let tab = machine.flatMap { services.machines.anyDaemon(machine: $0) }?.store.tab(idOrResource: id)
            return tab.flatMap { services.tabFavicon($0) }.flatMap { image in services.newTabPlaces.icon(image) { services.faviconURL(image) } }
        }, walk: { services.machines.allWorkspaces.map { workspace, daemon in services.newTabPlaces.mapped(workspace, machine: daemon.machineID) } })
    }

    /// The command line a terminal choice types: nil for an empty field,
    /// else the text run with a newline. The page's field is one line, so
    /// text with a line break is refused rather than run as several commands.
    static func command(_ text: String) -> String?? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains(where: \.isNewline) { return .none }
        return .some(trimmed.isEmpty ? nil : trimmed + "\n")
    }

    /// The page a new tab shows beside `selected`: its folder inherited and
    /// the location bar's suggestions, with the field empty.
    /// `window` is where the page shows (the active one when nil; a panel counts as the window
    /// that owns it): its dots' last pick comes first, then the saved `tabs.newTabTemplate` (cx-l1jv).
    static func page(_ services: AppServices, selected: TabModel?, window: NSWindow? = nil,
                     pane: PaneController? = nil, paletteActions: Bool = true) -> AgentPaneNewTab {
        let selectedID = selected?.id
        let hotkeys = newActions.compactMapValues { services.registry.shortcutDisplay(for: $0) }
        // An SSH or Cloud tab's page shows that machine's folder, never this Mac's home (cx-gaq9).
        let machine = NewTabPageMachine(services, selected: selected, pane: pane)
        var bar = omnibar(services, excluding: selectedID, paletteActions: paletteActions)
        // A page on another machine offers that machine's folders only (cx-k21v).
        if let remote = machine.remoteFolders { (bar.folders, bar.projects) = (remote, remote) }
        return AgentPaneNewTab(
            kind: kind(selectedID: selectedID, selectedKind: selected?.kind),
            // The source tab's folder is what the page's chat or terminal starts in; the field
            // itself always starts empty, with its placeholder (never `~` or a URL).
            hotkeys: hotkeys, cwd: machine.cwd,
            omnibar: bar,
            projects: machine.remoteFolders ?? projects(services),
            layout: NewTabTunables.layout.value.pageLayout,
            lastAgent: services.newTabChoices.agent, lastPicks: services.newTabChoices.picks,
            home: machine.home,
            template: services.settings?.snapshot.newTabTemplate?.rawValue
        ).showingApp(services.settings?.snapshot.newTabApp).showingClock(services.settings?.snapshot.newTabClock).dismissingHarnessHint(services.newTabChoices.harnessHintDismissed).listingAllChats(showsAllChats(services))
            .startingIn(machine.remoteFolders == nil ? services.newTabChoices : nil)
            .warmedOnThisMac(machine.remoteFolders == nil)
    }

    /// What a prewarmed spare page loads with (NewTabSparePool): the design and remembered choices; no tab
    /// context (its handshake folder is no tab's). The pool then gives it the context a Cmd-T would.
    static func sparePage(_ services: AppServices) -> AgentPaneNewTab {
        AgentPaneNewTab(
            kind: .agent, hotkeys: newActions.compactMapValues { services.registry.shortcutDisplay(for: $0) },
            layout: NewTabTunables.layout.value.pageLayout, lastAgent: services.newTabChoices.agent,
            lastPicks: services.newTabChoices.picks, home: NSHomeDirectory(),
            template: services.settings?.snapshot.newTabTemplate?.rawValue
        ).showingApp(services.settings?.snapshot.newTabApp).showingClock(services.settings?.snapshot.newTabClock).dismissingHarnessHint(services.newTabChoices.harnessHintDismissed).listingAllChats(showsAllChats(services))
            .startingIn(services.newTabChoices).warmedOnThisMac().parkedSpare()
    }

    /// Show All Chats on New Tab (`sidebar.showChats`; All chats left the sidebar for this page, cx-n0i9).
    static func showsAllChats(_ services: AppServices) -> Bool { services.settings?.snapshot.sidebarSections.showChats ?? true }

    /// Startup folders only without `project-list-v1`; else the page asks `project.list` (removals win, cx-m0p7).
    static func projects(_ services: AppServices) -> [String] { services.machines.local.projectStore == nil ? services.onboarding.projectFolders : [] }

    /// The page's handler: `open` is the pane's (it replaces the page with
    /// a tab); the location bar's jumps, the shortcut and default-kind edits
    /// and the chat record go through `services`.
    static func handler(_ services: AppServices, cwd: String?,
                        open: @escaping (String, AgentPaneOpenTab) -> Void) -> NewTabPageHandler {
        NewTabPageHandler(
            open: open,
            typeAhead: { [weak services] key, text in services?.newTabTypeAhead.update(key, text: text) },
            remember: { [weak services] pick in services?.newTabChoices.remember(pick); services?.newTabSpares.choicesDidChange() },
            edit: { [weak services] edit in if let services { self.edit(edit, services: services) } },
            jump: { [weak services] target, id in if let services { jump(target, id: id, services: services) } },
            editShortcut: { [weak services] kind in if let services { editShortcut(kind, services: services) } },
            browseProject: { [weak services] in
                guard let services, let path = await NewTabPage.chooseFolder(in: services.windows.active?.window)?.path else { return nil }
                return await services.machines.local.projectStore?.picked(path) ?? path
            },
            listProjects: { [weak services] query in
                guard let services else { return [] }
                if let paths = await services.machines.local.projectStore?.pickerPaths(query: query, limit: AgentPaneOmnibar.maximumEntries) { return paths }
                let hints = services.history.agents.sessions.compactMap(\.cwd) + services.daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).compactMap(\.cwd)
                return await Task.detached {
                    RecentProjectScan.live().complete(query: query ?? "", hints: hints, limit: AgentPaneOmnibar.maximumEntries)
                }.value
            },
            // As the palette runs its row: an action that needs arguments asks for them there. A row it refuses now (it cannot run, or its title changed) leaves the bar's list or changes in it: the actions are read again.
            action: { [weak services] id, shown in
                if let services, !services.palette.runCommand(ActionID(rawValue: id), shown: shown, relativeTo: services.windows.active?.window) { fillPaletteActions(services, again: true) }
            },
            listsAtViewMake: { [weak services] key in
                guard let services else { return nil }
                fillPaletteActions(services)
                guard services.newTabPlaces.rows != nil else { return nil }
                return NewTabPage.places(services, excluding: key, current: services.workspaceID(ofTab: key))
            },
            toolbarMenu: { [weak services] key in
                services.map { s in
                    AgentPaneNewTabToolbarMenuContext(tabKey: key, registry: s.registry,
                        profileMenu: { scope in BrowserToolbarHandlers.profileMenu(forTab: key, services: s, profileSwitchAction: "browserProfile.newTab", scope: scope) },
                        extensions: { s.cache.cef.extensionStore(for: s.cache.tabModel(key).map { s.browserProfiles.engineProfile(for: $0, incognito: false) } ?? .default)?.extensions.filter(\.isEnabled).map { ($0.id, $0.name) } ?? [] },
                        showInToolbar: { let pin = BrowserToolbarButtonsSetting.menuToggle(s.settings); return BrowserToolbarButtonsView.showInToolbarItem(pinned: s.settings.map(BrowserToolbarButtonsSetting.current)?.pinned ?? BrowserToolbarButtonsSetting.fallback, enabled: pin.enabled) { [weak r = s.registry] in BrowserToolbarHandlers.runToolbarPin($0.rawValue, registry: r, fallback: pin.toggle) } })
                }
            }
        )
    }

    /// Through the palette's switchers, the one path that reveals a tab's or
    /// workspace's window and selects it.
    static func jump(_ target: AgentPaneJumpTarget, id: String, services: AppServices) {
        // Back returns to this page (Leo 2026-10-06).
        services.locationTrail.noteJump()
        // A pick here is a pick in the palette's history too: the row ranks higher in both.
        switch target {
        case .tab: services.palette.model.recordUse("tab:\(id)")
        case .workspace: services.palette.model.recordUse("workspace:\(id)")
        case .closed: break
        }
        switch target {
        case .tab: PaletteSourcesBridge.TabSource(services: services).selectTab(id: id)
        case .workspace: PaletteSourcesBridge.WorkspaceSource(services: services).selectWorkspace(id: id)
        case .closed: NewTabClosed.reopen(id, services: services)
        }
    }

    /// The style switch's pick, written as Settings would (a refusal is logged; the next New Tab
    /// shows what the file says).
    static func edit(_ edit: AgentPaneNewTabEdit, services: AppServices) {
        guard let settings = services.settings else { return }
        switch edit {
        case .template(let template): Task { await settings.saveNewTabTemplate(template) }
        }
    }

    static func editShortcut(_ kind: AgentPaneTabKind, services: AppServices) {
        guard let id = newActions[kind] else { return }
        services.palette.show(.keyboardShortcuts)
        services.palette.shortcutRecorder.begin(id)
    }

    /// Focus Location Bar (Cmd-L) on an already-shown New Tab page: when the native omnibar row
    /// shows, release any armed Cmd-T hold so late `newTab.inputReady` cannot steal focus back, and
    /// avoid poking the web page with `.focusPane` when this pane is already focused.
    @MainActor static func focusShownLocation(key: String, in pane: PaneController) {
        let services = pane.services, view = services.agentTabs.view(for: key), window = services.windowController(showing: pane)
        if view?.showsToolbarRow == true {
            services.keyRouter.newTabInputCoordinator.releaseForLocationBar(in: pane.view.window)
            if window?.focus.state.pane != pane.paneKey { window?.focus.send(.focusPane(pane.paneKey, source: .intent)) }
        } else {
            window?.focus.send(.focusPane(pane.paneKey, source: .intent))
        }
        view?.focusLocation()
    }

    @MainActor static func focusCompactLocation(_ field: NewTabOmnibarRow, in pane: PaneController) {
        pane.services.keyRouter.newTabInputCoordinator.releaseForLocationBar(in: pane.view.window)
        if case .agent(let page) = pane.currentContent, page.model.newTab != nil { page.suppressNewTabAutoFocus() }
        field.focusLocation()
    }
}

extension PaneController {
    /// New Tab Page: an agent tab showing the new tab page, where the store
    /// places a new tab, with the selected tab's kind selected and folder inherited
    /// (``NewTabPage/open(in:seed:reusingShown:then:)``).
    /// `then` gets the new tab's id once the store made it.
    /// `reusingShown`: see ``NewTabPage/open(in:seed:reusingShown:then:)``.
    func newTabPage(seed: AgentPaneSeedSource? = nil, reusingShown: Bool = false, then: (@MainActor (String) -> Void)? = nil) {
        NewTabPage.open(in: self, seed: seed, reusingShown: reusingShown, then: then)
    }

    /// Focus Location Bar: a browser tab's address bar; on a New Tab page the browser's omnibar row over it
    /// (`NewTabOmnibarRow`); the pane's own field in the tab row while it shows (compact: a chat's, a terminal's; Lucas
    /// 2026-12-05: "cmd L inside a chat should take you to the omnibar"); in a chat dock beside a browser that browser's
    /// address bar; in an agent chat its composer; anywhere else a new New Tab page, whose field takes the keyboard (cx-e2aa). ⌃L stays the terminal's (clear screen).
    func focusLocation(_ invocation: ActionInvocation) {
        if case .browser = currentContent {
            _ = services.registry.perform("focusBrowserAddressBar", invocation: invocation)
            return
        }
        // A Markdown tab has the browser's omnibar row above its page (markdown-omnibar-DESIGN.md).
        if case .page(let view) = currentContent, let bar = view.topBar as? MarkdownOmnibarBar { return bar.focusLocation() }
        // A docked chat (Home's Chief dock) has no address bar: the browser beside it (focused last, else first) takes Cmd-L.
        if let workspace, let beside = workspace.workspace.screens.lazy.compactMap({ $0.panesBeside(dockedChat: self.pane.handle) }).first,
           let browser = (workspace.recentPanes.compactMap { workspace.panes[$0] } + beside.compactMap { workspace.pane(for: $0.handle) }).first(where: { pane in
               guard case .browser? = pane.currentContent else { return false }
               return beside.contains { $0.handle == pane.pane.handle } }), let window = services.windowController(showing: browser) {
            window.focus.send(.focusPane(browser.paneKey, source: .intent))
            window.focus.send(.focusTarget(.addressBar, source: .intent))
            return
        }
        // The pane's own field in the tab row (compact): a chat's, a terminal's. After the docked chat's case: beside a browser, that browser's bar is the location bar.
        if let field = view.rowField.shownOwnRow as? NewTabOmnibarRow { return NewTabPage.focusCompactLocation(field, in: self) }
        // An agent chat: its composer takes the keyboard, not a new New Tab page beside it.
        if case .agent(let view) = currentContent, view.model.newTab == nil {
            view.focusComposer()
            return
        }
        // `open` focuses the field of a New Tab page already showing, else opens one. In a pane
        // of another machine it is the same page; nothing starts there before a send (cx-k21v).
        NewTabPage.open(in: self, seed: nil, reusingShown: true)
    }
}
