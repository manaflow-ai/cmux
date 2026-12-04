import CmuxNextActions

extension PaletteController {
    // MARK: Pages

    /// Common intents and command families on the empty root; every catalog action plus directories and
    /// settings once the user types. Never the open workspaces or tabs: those are Cmd-P's and Search's.
    public func commandsPage() -> PalettePageSpec {
        let registryProvider = makeRegistryProvider()
        registryProvider.curatesEmptyRoot = true
        // The first frame reads the actions the empty root can show, not every catalog action (CMUX NEXT Stable perf
        // gate: 25-36 ms of Cmd-Shift-P's turn read every action's state).
        registryProvider.firstFrameRows = { [weak model] in
            guard let model else { return .init(keys: [], pins: []) }
            // Recent ranks from the strongest uses only (``RegistryPaletteProvider/FirstFrameRows/recentCandidates``), not
            // the whole history (up to 500 rows, which would read most of the catalog again).
            let recent = model.frecency.strongestKeys(RegistryPaletteProvider.FirstFrameRows.recentCandidates, now: model.now())
            return .init(keys: Set(recent), pins: model.searcher.rankSettings.withLock { $0.pins })
        }
        var providers: [any PaletteProvider] = [registryProvider]
        // Commands only: no open workspace, group, pane or tab rows, whatever is typed. Those are Cmd-P's (Go to
        // Workspace) and Search's (Cmd-Shift-A) (Lawrence 2026-11-15, msg 34162: "cmd shift p should NOT show
        // workspaces or tabs"; CmdShiftPListsCommandsOnlyTests keeps this page from reading those lists).
        if let source = sources.recentDirectories {
            providers.append(RecentDirectoriesPaletteProvider(source: source, showsItemsForEmptyQuery: false))
        }
        if let source = sources.settings {
            providers.append(SettingsPaletteProvider(source: source, showsItemsForEmptyQuery: false))
        }
        providers += sources.extraProviders
        let entry = model.scopeEntry
        if entry.listsScopesWhenTyping || entry.listsScopesWhenEmpty {
            providers.append(PaletteScopeListProvider(graph: model.navigation.graph, config: model.navigation.config, from: .root,
                                                      showsItemsForEmptyQuery: entry.listsScopesWhenEmpty))
        }
        var page = PalettePageSpec(
            id: "commands",
            title: PaletteStrings.commandsTitle,
            placeholder: PaletteStrings.searchPlaceholder,
            symbol: "command",
            providers: providers,
            showsRecent: true,
            scope: .root
        )
        page.mergesSectionsWhenTyping = true
        page.queryItems = goToRows()
        page.noMatchItems = noMatchRows(NoMatchPaletteRows.Kind.allCases)
        page.noMatchItemsTrailResults = true
        return previewingActions(page)
    }

    /// The highlighted row previews its action live when the action has a
    /// preview (`ActionRegistry.bindPreview`: a "Window Style: Card" row
    /// shows that style); another row, leaving the page or closing the
    /// palette puts the committed look back, and running the row keeps it.
    func previewingActions(_ page: PalettePageSpec) -> PalettePageSpec {
        var page = page
        let registry = registry
        page.onHighlight = { [weak registry] item in registry?.showPreview(item?.actionRefs.first?.action) }
        page.onLeave = { [weak registry] in registry?.endPreview() }
        return page
    }

    /// Scope `commands` (`>`): catalog actions only.
    func commandsOnlyPage() -> PalettePageSpec {
        previewingActions(PalettePageSpec(id: "commandsOnly", title: PaletteStrings.commandsTitle, placeholder: PaletteStrings.searchPlaceholder,
                                          symbol: "command", providers: [makeRegistryProvider()], showsRecent: true,
                                          scope: PaletteScopeID.commands))
    }

    /// Scope `scopes` (`?`): every scope, with its prefix and keyword.
    func scopeListPage() -> PalettePageSpec {
        PalettePageSpec(id: "scopes", title: PaletteStrings.scopesTitle, placeholder: PaletteStrings.scopesPlaceholder,
                        symbol: "square.grid.2x2",
                        providers: [PaletteScopeListProvider(graph: model.navigation.graph, config: model.navigation.config,
                                                             from: PaletteScopeID.scopes, showsItemsForEmptyQuery: true)],
                        scope: PaletteScopeID.scopes)
    }

    /// The page of a graph scope (`PaletteModel.scopePage`); `context` is
    /// the row a drill came from.
    func page(forScope id: PaletteScopeID, context: PaletteItem?) -> PalettePageSpec? {
        var page: PalettePageSpec?
        switch id {
        case .root: page = commandsPage()
        case PaletteScopeID.commands: page = commandsOnlyPage()
        case PaletteScopeID.tabs: page = sources.actionPages["tab.search"]?() ?? tabsPage()
        case PaletteScopeID.workspaces: page = workspacesPage()
        case PaletteScopeID.settings: page = settingsPage()
        case PaletteScopeID.shortcuts: page = keyboardShortcutsPage()
        case PaletteScopeID.scopes: page = scopeListPage()
        case PaletteScopeID.search: page = searchPage()
        case PaletteScopeID.chats: page = chatsPage()
        case PaletteScopeID.thisWorkspace: page = thisWorkspacePage()
        case PaletteScopeID.sessions: page = sessionsPage()
        default: page = sources.scopes.first { $0.descriptor.id == id }?.page(context)
        }
        page?.scope = id
        return page
    }

    public func keyboardShortcutsPage() -> PalettePageSpec {
        PalettePageSpec(
            id: "shortcuts",
            title: PaletteStrings.shortcutsTitle,
            placeholder: PaletteStrings.shortcutsPlaceholder,
            symbol: "keyboard",
            providers: [{
                let provider = KeyboardShortcutsPaletteProvider(registry: registry)
                if shortcutRecorder.editor != nil { provider.editShortcut = { [weak self] in self?.shortcutRecorder.begin($0) } }
                return provider
            }()]
        )
    }

    /// Go to Workspace (Cmd-P): the workspaces, and once the user types the
    /// sidebar groups, panes and tabs too, ranked in one list.
    public func workspacesPage() -> PalettePageSpec? {
        guard let source = sources.workspaces else { return nil }
        var providers: [any PaletteProvider] = [WorkspacePaletteProvider(source: source, showsItemsForEmptyQuery: true)]
        if let navigation = sources.navigation { providers.append(NavigationPaletteProvider(source: navigation)) }
        var page = PalettePageSpec(
            id: "workspaces",
            title: PaletteStrings.workspacesTitle,
            placeholder: sources.navigation == nil ? PaletteStrings.workspacesPlaceholder : PaletteStrings.goToAnythingPlaceholder,
            symbol: "rectangle.stack",
            providers: providers,
            showsRecent: true
        )
        page.mergesSectionsWhenTyping = sources.navigation != nil
        page.queryItems = goToRows()
        page.noMatchItems = noMatchRows([.newWorkspace, .askAgent])
        page.noMatchItemsTrailResults = true
        return page
    }

    /// Rows for a typed query that matched nothing (`NoMatchPaletteRows`), of `kinds` in that order.
    func noMatchRows(_ kinds: [NoMatchPaletteRows.Kind]) -> @MainActor (String) -> [PaletteItem] {
        let rows = NoMatchPaletteRows(kinds: kinds)
        return { [weak self] query in
            guard let self else { return [] }
            return rows.items(query, registry: self.registry, source: self.sources.goTo)
        }
    }

    /// Open and Ask Agent rows for a typed path or web address, first in
    /// Cmd-P and Cmd-Shift-P; nil without a go-to source.
    func goToRows() -> (@MainActor (String) -> [PaletteItem])? {
        guard sources.goTo != nil else { return nil }
        let resolver = GoToPaletteResolver()
        return { [weak self] query in
            guard let self else { return [] }
            let state = self.model.current
            let stateGeneration = state?.generation
            return resolver.items(query, source: self.sources.goTo) { [weak self, weak state] in
                guard let self, let state, self.model.current === state,
                      state.generation == stateGeneration, state.query == query else { return }
                self.model.search(state)
            }
        }
    }

    public func tabsPage() -> PalettePageSpec? {
        guard let source = sources.tabs else { return nil }
        return PalettePageSpec(
            id: "tabs",
            title: PaletteStrings.tabsTitle,
            placeholder: PaletteStrings.tabsPlaceholder,
            symbol: "rectangle.stack",
            providers: [TabPaletteProvider(source: source, showsItemsForEmptyQuery: true)],
            showsRecent: true
        )
    }

    func openInPage() -> PalettePageSpec? {
        guard let source = sources.openIn else { return nil }
        return PalettePageSpec(
            id: "openIn",
            title: PaletteStrings.openInTitle,
            placeholder: PaletteStrings.openInPlaceholder,
            symbol: "arrow.up.forward.app",
            providers: [OpenInPaletteProvider(source: source, showsItemsForEmptyQuery: true)],
            showsRecent: true
        )
    }

    func settingsPage() -> PalettePageSpec? {
        guard let source = sources.settings else { return nil }
        return PalettePageSpec(
            id: "settings",
            title: PaletteStrings.settingsTitle,
            placeholder: PaletteStrings.settingsPlaceholder,
            symbol: "switch.2",
            providers: [SettingsPaletteProvider(source: source, showsItemsForEmptyQuery: true)]
        )
    }

    /// Registry provider with the palette-served actions: nested lists and
    /// inline rename entries backed by the sources.
    func makeRegistryProvider() -> RegistryPaletteProvider {
        let provider = RegistryPaletteProvider(registry: registry)
        provider.rows = registryRows
        provider.hiddenIDs.formUnion(hiddenActionIDs?() ?? [])
        if shortcutRecorder.editor != nil { provider.editShortcut = { [weak self] in self?.shortcutRecorder.begin($0) } }
        provider.targets = sources.targets
        provider.targetCreators = sources.targetCreators
        provider.capturedTargets = capturedTargets
        provider.argumentPreview = sources.argumentPreview
        provider.argumentSwatches = sources.argumentSwatches
        provider.effectOverrides["palette.searchShortcuts"] = { [weak self] in
            self.map { .push($0.keyboardShortcutsPage()) }
        }
        provider.effectOverrides["goToWorkspace"] = { [weak self] in
            self?.workspacesPage().map { .push($0) }
        }
        for (id, make) in sources.actionPages {
            provider.effectOverrides[id] = { make().map { .push($0) } }
        }
        provider.effectOverrides["palette.terminalOpenDirectory"] = { [weak self] in
            self?.openInPage().map { .push($0) }
        }
        provider.effectOverrides["palette.toggleSetting"] = { [weak self] in
            self?.settingsPage().map { .push($0) }
        }
        provider.effectOverrides["renameTab"] = { [weak self] in
            guard let source = self?.sources.tabs, let tab = source.tabs.first(where: \.isSelected) else { return nil }
            return .textInput(PaletteTextInputSpec(
                id: "rename-tab:\(tab.id)",
                title: PaletteStrings.renameTab,
                placeholder: PaletteStrings.tabNamePlaceholder,
                initialText: tab.title,
                skipsUnchangedText: true,
                submitTitle: PaletteStrings.renameTo,
                submit: { source.renameTab(id: tab.id, to: $0) }
            ))
        }
        provider.effectOverrides["renameWorkspace"] = { [weak self] in
            guard let source = self?.sources.workspaces,
                  let workspace = source.workspaces.first(where: \.isSelected)
            else { return nil }
            return .textInput(PaletteTextInputSpec(
                id: "rename-workspace:\(workspace.id)",
                title: PaletteStrings.renameWorkspace,
                placeholder: PaletteStrings.workspaceNamePlaceholder,
                initialText: workspace.title,
                skipsUnchangedText: true,
                submitTitle: PaletteStrings.renameTo,
                submit: { source.renameWorkspace(id: workspace.id, to: $0) }
            ))
        }
        return provider
    }

    func page(for mode: PaletteMode) -> PalettePageSpec {
        switch mode {
        case .commands: return commandsPage()
        case .keyboardShortcuts: return page(forScope: PaletteScopeID.shortcuts, context: nil) ?? commandsPage()
        case .workspaces: return page(forScope: PaletteScopeID.workspaces, context: nil) ?? commandsPage()
        case .tabs: return tabsPage() ?? commandsPage()
        }
    }
}
