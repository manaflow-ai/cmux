import AppKit
public import CmuxNextActions
public import CmuxNextDesign

/// Applies a parsed cmux.json snapshot to the live objects on the main
/// actor: `DesignSettings` (density, metric overrides and pane chrome) and the action
/// registry (shortcut overrides). The file is the source of truth, so a key
/// removed from the file reverts to its default on the next apply.
@MainActor
public final class SettingsApplier {
    public let design: DesignSettings
    public let registry: ActionRegistry
    /// Action IDs whose shortcut override came from the file last time, so
    /// removing a binding from the file restores the default.
    private var appliedShortcutIDs: Set<ActionID> = []
    /// Same for key routing tiers.
    private var appliedTierIDs: Set<ActionID> = []

    public init(design: DesignSettings = .shared, registry: ActionRegistry) {
        self.design = design
        self.registry = registry
    }

    public static var validDensities: Set<String> { Set(DensityPreset.allCases.map(\.rawValue)) }
    public static var validMetrics: Set<String> { Set(MetricKey.allCases.map(\.rawValue)) }

    /// Read the same effective root as the agent page, including live previews and managed values.
    func applyChatSizing(_ snapshot: CmuxConfigSnapshot) {
        let fontSize = SettingsSchema.descriptor(for: AgentPaneDisplaySettingsSchema.fontSizePath)
        let points = CGFloat(fontSize?.effectiveValue(in: snapshot.root)?.doubleValue ?? AgentPaneDisplaySettingsSchema.fontSizeDefault)
        if design.chatFontSize != points { design.chatFontSize = points }
        let agentPaneZoom = CGFloat(min(max(snapshot.agentPaneZoom, AgentPaneZoomSetting.range.lowerBound), AgentPaneZoomSetting.range.upperBound))
        if design.agentPaneZoom != agentPaneZoom { design.agentPaneZoom = agentPaneZoom }
        let chiefZoom = CGFloat(min(max(snapshot.chiefZoom, ChiefZoomSetting.range.lowerBound), ChiefZoomSetting.range.upperBound))
        if design.chiefZoom != chiefZoom { design.chiefZoom = chiefZoom }
    }

    /// Applies `snapshot` and returns every diagnostic: the parse
    /// diagnostics, unknown action IDs, chords, and shortcut conflicts.
    @discardableResult
    public func apply(_ snapshot: CmuxConfigSnapshot) -> [SettingsDiagnostic] {
        var diagnostics = snapshot.diagnostics
        if diagnostics.contains(where: { $0.kind == .unreadableFile && $0.file == nil }) {
            // Keep the last good state rather than resetting everything. A theme file that does not
            // parse holds nothing back: its last good text (or none) is already in the snapshot.
            return diagnostics
        }

        if design.showModifierHoldHints != snapshot.showModifierHoldHints { design.showModifierHoldHints = snapshot.showModifierHoldHints }
        let qwertyPositions = snapshot.keyboardStyle.shortcutLayout == .qwertyPositions
        if registry.matchesQwertyPositions != qwertyPositions {
            registry.matchesQwertyPositions = qwertyPositions
        }
        let terminals = snapshot.newTabTemplate == .terminal
        if registry.terminalsWorkStyle != terminals { registry.terminalsWorkStyle = terminals }
        if design.customDensities != snapshot.customDensities { design.customDensities = snapshot.customDensities }
        let density = snapshot.selectedDensity
        if design.densityTokens != density { design.densityTokens = density }
        let densityFromThemeFile = snapshot.themeDensity != nil
        if design.densityFromThemeFile != densityFromThemeFile { design.densityFromThemeFile = densityFromThemeFile }
        let uiScale = DesignSettings.clampedUIScale(CGFloat(snapshot.uiScale))
        if design.uiScale != uiScale { design.uiScale = uiScale }
        let interfaceScale = DesignSettings.clampedInterfaceScale(CGFloat(snapshot.interfaceScale))
        if design.interfaceScale != interfaceScale { design.interfaceScale = interfaceScale }
        applyChatSizing(snapshot)
        if design.animationSpeed != snapshot.animationSpeed { design.animationSpeed = snapshot.animationSpeed }
        if design.enabledAnimations != snapshot.animationKinds.enabled { design.enabledAnimations = snapshot.animationKinds.enabled }
        if design.paneAnimations != snapshot.paneAnimations { design.paneAnimations = snapshot.paneAnimations }
        if design.calmMode != snapshot.calmMode { design.calmMode = snapshot.calmMode }
        if design.animationsEnabled != snapshot.motionCategories.enabled { design.animationsEnabled = snapshot.motionCategories.enabled }
        if design.disabledAnimationCategories != snapshot.motionCategories.disabled {
            design.disabledAnimationCategories = snapshot.motionCategories.disabled
        }
        if design.homeChannelsEnabled != snapshot.homeChannelsEnabled { design.homeChannelsEnabled = snapshot.homeChannelsEnabled }
        let chiefBubblesThemed = snapshot.homeChiefBubbleStyle == HomeChiefBubbleStyle.theme.rawValue
        if design.homeChiefBubblesThemed != chiefBubblesThemed { design.homeChiefBubblesThemed = chiefBubblesThemed }
        if design.homeBubbleColors != snapshot.homeBubbleColors { design.homeBubbleColors = snapshot.homeBubbleColors }
        if design.centerFocusedColumn != snapshot.centerFocusedColumn { design.centerFocusedColumn = snapshot.centerFocusedColumn }
        if design.tabOverflow != snapshot.tabOverflow { design.tabOverflow = snapshot.tabOverflow }
        if design.tabShellIconTheme != snapshot.tabShellIconTheme { design.tabShellIconTheme = snapshot.tabShellIconTheme }
        if design.verticalTabs != snapshot.verticalTabs { design.verticalTabs = snapshot.verticalTabs }
        if design.verticalTabsExpandOnHover != snapshot.verticalTabsExpandOnHover { design.verticalTabsExpandOnHover = snapshot.verticalTabsExpandOnHover }
        if design.hideLoneChatTab != snapshot.hideLoneChatTab { design.hideLoneChatTab = snapshot.hideLoneChatTab }
        if design.stripScrollbar != snapshot.stripScrollbar { design.stripScrollbar = snapshot.stripScrollbar }
        if design.sidebarSections != snapshot.sidebarSections { design.sidebarSections = snapshot.sidebarSections }
        let agentBadges = AgentBadgesExperiment(switches: snapshot.experimentSwitches)
        if design.agentBadges != agentBadges { design.agentBadges = agentBadges }
        let terminalAgentMarks = snapshot.experimentSwitches["terminalAgentMark"] == true
        if design.terminalAgentMarks != terminalAgentMarks { design.terminalAgentMarks = terminalAgentMarks }
        if design.hoverCardsEnabled != snapshot.hoverCards.enabled { design.hoverCardsEnabled = snapshot.hoverCards.enabled }
        let pageDeveloperTools = AppPageDevToolsSetting().value(in: snapshot.root)
        if design.pageDeveloperTools != pageDeveloperTools { design.pageDeveloperTools = pageDeveloperTools }
        let pointAtElementInMenus = PointAtElementMenusSetting().value(in: snapshot.root)
        if design.pointAtElementInMenus != pointAtElementInMenus { design.pointAtElementInMenus = pointAtElementInMenus }
        let dragReorderHaptics = DragReorderHapticsSetting().value(in: snapshot.root)
        if design.dragReorderHaptics != dragReorderHaptics { design.dragReorderHaptics = dragReorderHaptics }
        if design.colorTransition != snapshot.colorTransition.transition { design.colorTransition = snapshot.colorTransition.transition }
        if design.inactiveWindowDim != snapshot.inactiveWindowDim { design.inactiveWindowDim = snapshot.inactiveWindowDim }
        if design.wallpaperTint != snapshot.wallpaperTint { design.wallpaperTint = snapshot.wallpaperTint }
        if design.wallpaperLighting != snapshot.wallpaperLighting { design.wallpaperLighting = snapshot.wallpaperLighting }
        if design.liveWallpaperFrameRate != snapshot.liveWallpaperFrameRate {
            design.liveWallpaperFrameRate = snapshot.liveWallpaperFrameRate
        }
        if design.agentSignature != snapshot.agentSignature { design.agentSignature = snapshot.agentSignature }
        if design.backgroundPlacements != snapshot.backgroundPlacements { design.backgroundPlacements = snapshot.backgroundPlacements }
        if design.agentGlowEnabled != snapshot.agentGlow { design.agentGlowEnabled = snapshot.agentGlow }
        if design.previousGlass != snapshot.previousGlass { design.previousGlass = snapshot.previousGlass }
        let hoverCardDelay = Duration.milliseconds(Int(snapshot.hoverCards.delayMilliseconds.rounded()))
        if design.hoverCardDelay != hoverCardDelay { design.hoverCardDelay = hoverCardDelay }
        let workspaceHoverCard = snapshot.hoverCards.workspaceCardOptions
        if design.workspaceHoverCard != workspaceHoverCard { design.workspaceHoverCard = workspaceHoverCard }
        let groupHoverCard = snapshot.hoverCards.groupCardOptions
        if design.groupHoverCard != groupHoverCard { design.groupHoverCard = groupHoverCard }
        if design.splitSizing != snapshot.splitSizing { design.splitSizing = snapshot.splitSizing }
        if design.newColumnWidth != snapshot.newColumnWidth { design.newColumnWidth = snapshot.newColumnWidth }
        if design.dockColumnEdge != snapshot.dockColumnEdge { design.dockColumnEdge = snapshot.dockColumnEdge }
        if design.dockColumnMode != snapshot.dockColumnMode { design.dockColumnMode = snapshot.dockColumnMode }
        if design.frameOrientation != snapshot.frameOrientation { design.frameOrientation = snapshot.frameOrientation }
        if design.layoutRows != snapshot.layoutRows { design.layoutRows = snapshot.layoutRows }
        if design.focusFollowsMouse != snapshot.focusFollowsMouse { design.focusFollowsMouse = snapshot.focusFollowsMouse }
        if design.fadeInactivePanes != snapshot.fadeInactivePanes { design.fadeInactivePanes = snapshot.fadeInactivePanes }
        if design.layoutScrollAreas != snapshot.layoutScrollAreas { design.layoutScrollAreas = snapshot.layoutScrollAreas }
        if design.layoutScrollModifier != snapshot.layoutScrollModifier { design.layoutScrollModifier = snapshot.layoutScrollModifier }
        if design.pagesHandleCommandScroll != snapshot.pagesHandleCommandScroll {
            design.pagesHandleCommandScroll = snapshot.pagesHandleCommandScroll
        }
        if design.minimumPaneContentSize != snapshot.minimumPaneContentSize { design.minimumPaneContentSize = snapshot.minimumPaneContentSize }
        if design.closeFocus != snapshot.closeFocus { design.closeFocus = snapshot.closeFocus }
        if design.defaultColumnWidth != snapshot.defaultColumnWidth { design.defaultColumnWidth = snapshot.defaultColumnWidth }
        if design.focusRing != snapshot.focusRing { design.focusRing = snapshot.focusRing }
        if design.flourishes != snapshot.flourishes { design.flourishes = snapshot.flourishes }
        if design.sidebarBorder != snapshot.sidebarBorder { design.sidebarBorder = snapshot.sidebarBorder }
        if design.attention != snapshot.attention { design.attention = snapshot.attention }
        if design.statusIndicator != snapshot.statusIndicator {
            design.statusIndicator = snapshot.statusIndicator
            if design === DesignSettings.shared { StatusIndicatorAppearance.shared.refresh() }
        }
        if design.statusBehavior != snapshot.statusBehavior { design.statusBehavior = snapshot.statusBehavior }
        let titlebar = ChromePlacementSetting.effectiveTitlebar(snapshot)
        if design.titlebar != titlebar { design.titlebar = titlebar }
        if design.titlebarButtons != snapshot.titlebarButtons { design.titlebarButtons = snapshot.titlebarButtons }
        if design.plusButton != snapshot.plusButton { design.plusButton = snapshot.plusButton }
        Self.applyPlacement(snapshot, to: design)
        if design.borders != snapshot.borders { design.borders = snapshot.borders }
        let drawnMenus = SidebarDrawnMenusSetting().value(in: snapshot.root)
        if design.sidebarDrawnMenus != drawnMenus { design.sidebarDrawnMenus = drawnMenus }
        let liquidGlass = LiquidGlassSetting.effective(in: snapshot)
        if design.liquidGlass != liquidGlass { design.liquidGlass = liquidGlass }
        if design.fontSmoothing != snapshot.fontSmoothing { design.fontSmoothing = snapshot.fontSmoothing }
        let appFont = AppFontSetting().value(in: snapshot.root)
        if design.appFont != appFont { design.appFont = appFont }
        // `experiments.*`: every switch that is on, by name (CmuxConfigSnapshot+Experiments.swift), for
        // every page's theme and the native menus.
        let experiments = snapshot.experimentSwitches.filter(\.value).merging(design.releaseGates) { _, gate in gate } // the App's release gates stay (ReleaseGates.swift)
        if design.experiments != experiments { design.experiments = experiments }
        if design.focusIndicator != snapshot.focusIndicator { design.focusIndicator = snapshot.focusIndicator }
        if design.inactiveTabStyle != snapshot.inactiveTabStyle { design.inactiveTabStyle = snapshot.inactiveTabStyle }
        for key in MetricKey.allCases {
            let value = snapshot.metrics[key.rawValue].map { CGFloat($0) }
            let range = DesignSettings.allowedRange(key)
            let clamped = value.map { min(max($0, range.lowerBound), range.upperBound) }
            // Skip no-op writes so observers do not re-lay out on every save.
            if design.overrides[key] != clamped { design.setOverride(key, value) }
        }

        design.setPaneChrome(snapshot.paneChrome)
        Self.applyMenuLook(snapshot, to: design)
        // `experiments.menuStyleV2` for the right-click NSMenu (CmuxNextActions reads no DesignSettings).
        let menuStyleV2 = design.experiment("menuStyleV2")
        if registry.contextMenuStyleV2 != menuStyleV2 { registry.contextMenuStyleV2 = menuStyleV2 }

        var applied: Set<ActionID> = []
        for (rawID, binding) in snapshot.shortcuts.sorted(by: { $0.key < $1.key }) {
            let path = "shortcuts.bindings.\(rawID)"
            let requested = ActionID(rawValue: rawID)
            guard registry.descriptor(for: requested) != nil || registry.isBound(requested) else {
                diagnostics.append(SettingsDiagnostic(kind: .unknownAction, path: path, message: "no action with this id"))
                continue
            }
            let id = registry.canonicalID(for: requested)
            var keys: [[Shortcut]] = []
            for key in binding.keys {
                switch key {
                case .stroke(let stroke):
                    keys.append([Self.shortcut(for: stroke)])
                case .chord(let first, let second):
                    // Only Command and Control chords reach the key router.
                    guard first.command || first.control else {
                        diagnostics.append(SettingsDiagnostic(kind: .unsupportedChord, path: path,
                                                              message: binding.keys.count > 1
                                                                  ? "the first key of a chord needs cmd or ctrl; this key is skipped"
                                                                  : "the first key of a chord needs cmd or ctrl; the default shortcut stays"))
                        continue
                    }
                    keys.append([Self.shortcut(for: first), Self.shortcut(for: second)])
                case .unbound, .alternates:
                    continue
                }
            }
            // A numbered family (`⌘1…9`) is named by one key.
            if keys.count > 1, registry.descriptor(for: id)?.shortcutFamily != nil {
                diagnostics.append(SettingsDiagnostic(kind: .invalidValue, path: path,
                                                      message: "a numbered family takes one key; only the first is used"))
                keys = [keys[0]]
            }
            if binding.keys.isEmpty {
                setOverride(nil, for: id)
            } else if let primary = keys.first {
                if primary.count == 1 {
                    setOverride(primary[0], for: id)
                } else {
                    let chord = ShortcutChord(primary[0], primary[1])
                    if registry.chordOverrides[id] != chord { registry.setChordOverride(chord, for: id) }
                }
            } else {
                continue
            }
            // `{"any": [...]}`: the keys after the first run the action too.
            let alternates = Array(keys.dropFirst())
            if registry.alternateShortcuts[id] ?? [] != alternates { registry.setAlternateShortcuts(alternates, for: id) }
            applied.insert(id)
        }
        // `tabs.swapCmdTAndCmdN`: Cmd-T is New Workspace and Cmd-N New Tab, unless the user
        // bound either one above (then neither moves: half a swap would put two actions on one
        // key). Turning it off removes the pair like any other binding.
        let swap: [(ActionID, String)] = [("newTab.default", "n"), ("newTab", "t")]
        if snapshot.swapCmdTAndCmdN, !swap.contains(where: { applied.contains($0.0) }) {
            for (id, key) in swap {
                setOverride(Shortcut(key, modifiers: [.command]), for: id)
                applied.insert(id)
            }
        }
        // `tabs.commandDigits = tabs`: Cmd-1…9 select tabs and Ctrl-1…9 workspaces (the two trade
        // keys), unless the user bound either one above; then neither moves, as with the swap above.
        let digits: [(ActionID, NSEvent.ModifierFlags)] = [("selectSurfaceByNumber", [.command]), ("selectWorkspaceByNumber", [.control])]
        if snapshot.commandDigits == .tabs, !digits.contains(where: { applied.contains($0.0) }) {
            for (id, modifiers) in digits {
                setOverride(Shortcut("1", modifiers: modifiers), for: id)
                applied.insert(id)
            }
        }
        for id in appliedShortcutIDs.subtracting(applied) {
            registry.removeShortcutOverride(for: id)
        }
        appliedShortcutIDs = applied
        diagnostics += applyKeyTiers(snapshot.keyTiers)

        diagnostics += Self.conflictDiagnostics(in: registry)
        return diagnostics
    }

    /// `shortcuts.tiers`: a removed entry restores the catalog tier.
    private func applyKeyTiers(_ tiers: [String: String]) -> [SettingsDiagnostic] {
        var diagnostics: [SettingsDiagnostic] = []
        var applied: Set<ActionID> = []
        for (rawID, value) in tiers.sorted(by: { $0.key < $1.key }) {
            let requested = ActionID(rawValue: rawID)
            guard registry.descriptor(for: requested) != nil || registry.isBound(requested) else {
                diagnostics.append(SettingsDiagnostic(kind: .unknownAction, path: "shortcuts.tiers.\(rawID)", message: "no action with this id"))
                continue
            }
            let id = registry.canonicalID(for: requested)
            let tier = ActionKeyTier(configValue: value)
            if registry.keyTierOverrides[id] != tier { registry.setKeyTierOverride(tier, for: id) }
            applied.insert(id)
        }
        for id in appliedTierIDs.subtracting(applied) { registry.setKeyTierOverride(nil, for: id) }
        appliedTierIDs = applied
        return diagnostics
    }

    private func setOverride(_ shortcut: Shortcut?, for id: ActionID) {
        if let current = registry.shortcutOverrides[id], current == shortcut, registry.alternateShortcuts[id] == nil { return }
        registry.setShortcutOverride(shortcut, for: id)
    }

    /// The registry shortcut for a parsed stroke.
    public static func shortcut(for stroke: ShortcutStrokeSpec) -> Shortcut {
        var modifiers: NSEvent.ModifierFlags = []
        if stroke.command { modifiers.insert(.command) }
        if stroke.shift { modifiers.insert(.shift) }
        if stroke.option { modifiers.insert(.option) }
        if stroke.control { modifiers.insert(.control) }
        return Shortcut(stroke.key, modifiers: modifiers)
    }

    /// The config stroke for a registry shortcut (for writing back).
    public static func stroke(for shortcut: Shortcut) -> ShortcutStrokeSpec {
        ShortcutStrokeSpec(
            key: shortcut.key,
            command: shortcut.modifiers.contains(.command),
            shift: shortcut.modifiers.contains(.shift),
            option: shortcut.modifiers.contains(.option),
            control: shortcut.modifiers.contains(.control)
        )
    }

    /// One diagnostic per group of actions that claim the same shortcut in
    /// the same context.
    public static func conflictDiagnostics(in registry: ActionRegistry) -> [SettingsDiagnostic] {
        registry.shortcutConflictGroups().map { group in
            let shortcut = registry.shortcutDisplay(group.shortcut, for: group.ids[0])
            return SettingsDiagnostic(
                kind: .shortcutConflict,
                path: group.ids.map { "shortcuts.bindings.\($0.rawValue)" }.joined(separator: ", "),
                message: "\(shortcut) is bound to \(group.ids.map(\.rawValue).joined(separator: ", "))"
            )
        }
    }
}
