import AppKit
import CmuxNextActions
import CmuxNextAgentPane
import CmuxNextBridge
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import CmuxNextDesign
import CmuxNextTabs
import CmuxNextFocus
import CmuxNextLayout
import CmuxNextSettings
import os

extension PaneController {
    /// Asks for the tab's new name as a Cmd-Shift-P step that starts from its title; Return runs
    /// Rename Tab with it.
    func rename(_ id: StripTabID) {
        guard let tab = tab(id) else { return }
        services.registry.ask("renameTab", ActionInvocation(target: ActionTargetRef(kind: .tab, id: id.rawValue)),
                              ActionArgumentAsk(argument: "name", initialText: tab.displayTitle))
    }

    func commitRename(_ id: StripTabID, name: String) {
        guard let surface = tab(id)?.surface else { return }
        Task { [daemon] in
            await daemon.intend("rename-surface", .renameTab(surface: surface, name: name)) { connection in
                try await connection.renameTab(surface, to: name)
            }
        }
    }

    // MARK: Context menus

    /// A tab's menu, the same wherever it is opened on its strip: a browser
    /// tab drops what does not apply to a page.
    /// New <Kind> Tab reads as the kind `sameKind` names ("New Browser Tab").
    /// `selectionPins`: the menu is on one of several selected tabs, its rows act on all of them, and Pin pins them (true) or unpins.
    static func tabMenu(_ id: String, tab: TabModel?, keepsTab: Bool, sameKind: NewTabKind, registry: ActionRegistry, selectionPins: Bool? = nil, machineID: String? = nil) -> NSMenu {
        let menu = tabMenuEntries(id, tab: tab, keepsTab: keepsTab, registry: registry, arguments: selectionPins == nil ? [:] : ActionInvocation.tabSelectionArguments, machineID: machineID)
        // It sits in a submenu (More > New).
        func all(_ menu: NSMenu) -> [NSMenuItem] { menu.items + menu.items.compactMap(\.submenu).flatMap(all) }
        if let item = all(menu).first(where: { ActionRegistry.menuRun(of: $0)?.id == "newTab.ofKind" }),
           let title = registry.title(for: sameKind.newActionID) {
            item.title = title
        }
        return selectionPins.map { menu.namingTabSelection(pins: $0) } ?? menu
    }

    private static func tabMenuEntries(_ id: String, tab: TabModel?, keepsTab: Bool, registry: ActionRegistry, arguments: [String: ActionValue], machineID: String?) -> NSMenu {
        let target = ActionTargetRef(kind: .tab, id: id)
        // Home keeps its own tab: no promote entries (TabPromotion).
        let kept = Set(TabPromotion.menuRemovals(keepsTab: keepsTab))
        guard let tab, tab.kind == .browser else {
            // Hibernation discards a page; a terminal has none (Restart only once its shell ended).
            // Reload, Mute and Picture in Picture are a page's rows (Chrome's Reload, Mute Site).
            let pageRows: Set<ActionID> = ["hibernateTab", "wakeTab", "neverHibernateSite", "toggleTabAudioMute", "reloadTab", PictureInPictureHandlers.actionID]
            let entries = registry.contextMenuEntries(for: .tab, removing: kept.union(pageRows).union(TabRestart.hiddenMenuItems(tab)))
            return registry.makeContextMenu(for: .tab, target: target, entries: entries, arguments: arguments, customize: true, machineID: machineID)
        }
        // A browser tab offers the engine it is not on.
        let other: ActionID = tab.browserEngine == BrowserEngineTag.cef.rawValue ? "browser.openInChromium" : "browser.openInWebKit"
        // Keep-running does not apply to a page.
        let entries = registry.contextMenuEntries(for: .tab, removing: kept.union([other, "terminal.keep", TabRestart.action]))
        return registry.makeContextMenu(for: .tab, target: target, entries: entries, implied: .browserFocused, arguments: arguments, customize: true, machineID: machineID)
    }

    func contextMenu(for target: TabContextTarget) -> NSMenu? {
        let registry = services.registry
        switch target {
        case .tab(let id, let selection):
            // Building the menu selects nothing and moves no focus (#24913: the selection's focus
            // move made a Chromium page window key inside the right-click). The rows act on the
            // right-clicked tab, or on the selection it is one of (`AppActionContext.actionTabs`).
            let menu = Self.tabMenu(id.rawValue, tab: tab(id), keepsTab: TabPromotion.staysPut(tab: id.rawValue, in: workspace?.workspace),
                                    sameKind: NewTabKind.of(id.rawValue, tab: tab(id), services: services),
                                    registry: registry, selectionPins: selection.count > 1 ? stripModel.pinsAll(selection) : nil, machineID: daemon.machineID)
            if selection.count <= 1 { prependOwnRows(to: menu, tab: id.rawValue, model: tab(id)) }
            return (services.agentTabs.isAgentTab(id.rawValue, machine: daemon.machineID) ? menu.namingAgentChatLink() : menu).themeRows(in: view.themeScope.fullStrength)
        case .group(let group), .savedGroup(let group):
            let saved = daemon.store.savedTabGroups.contains { $0.openGroup?.rawValue == group.rawValue }
            return registry.makeContextMenu(for: .tabGroup, target: ActionTargetRef(kind: .tabGroup, id: group.rawValue),
                                            entries: TabGroupPinMenu.entries(saved: saved, registry: registry), customize: true).themeRows(in: view.themeScope.fullStrength)
        case .emptyStrip: // The tab bar's menu, the strip's or the vertical list's (makeTabStripMenu), with the address bar's layout row.
            let menu = registry.makeTabStripMenu(target: ActionTargetRef(kind: .pane, id: paneKey), machineID: daemon.machineID)
            return SearchBarLayoutMenuRow.add(to: menu, settings: services.settings).themeRows(in: view.themeScope.fullStrength)
        case .newTabButton:
            // The engine menu predicts a Chromium tab (ChromiumWarmup).
            services.chromiumWarmup.chromiumLikely(.newTabMenu)
            return registry.makePaneCreationMenu(target: ActionTargetRef(kind: .pane, id: paneKey), machineID: daemon.machineID)
                .themeRows(in: view.themeScope.fullStrength)
        }
    }

    /// The right-clicked tab's own first rows: Switch to Chat or Switch to Terminal on half of a terminal and chat pair
    /// (the pane toolbar's toggle is gone, user 2026-11-13), and on the selected tab the shown content's own rows (the
    /// docked Home's Chief Actions).
    private func prependOwnRows(to menu: NSMenu, tab id: String, model: TabModel?) {
        let toggle = model.map { terminalChatSwitchRows(tab: id, model: $0) } ?? []
        let content = stripModel.selectedID?.rawValue == id ? view.toolbar?.contentRows() ?? [] : []
        Self.prepend(toggle + content, to: menu)
    }

    /// Switch to Chat or Switch to Terminal for tab `id` (`model`) on half of a terminal and chat pair, else none:
    /// the tab's right-click leads with it (the pane's ⋮ that also did went with
    /// https://github.com/manaflow-ai/cmux/issues/53356). One walk of the machines' agents per menu, as the key's own.
    func terminalChatSwitchRows(tab id: String, model: TabModel) -> [NSMenuItem] {
        guard TerminalChatHandler.offersToggle(on: model, services: services) else { return [] }
        return Self.terminalChatRows(tab: id, registry: services.registry, machineID: daemon.machineID)
    }

    /// Toggle Terminal and Chat's row for tab `id`, running the action on that tab as its key does on the focused one;
    /// titled by the way it goes (the action's target title: Switch to Chat, Switch to Terminal).
    static func terminalChatRows(tab id: String, registry: ActionRegistry, machineID: String?) -> [NSMenuItem] {
        let menu = registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: id), entries: [.action(terminalChatToggle)],
                                            machineID: machineID)
        let rows = menu.items
        menu.removeAllItems()
        return rows
    }

    /// Puts `rows` first in `menu`, a separator after them.
    static func prepend(_ rows: [NSMenuItem], to menu: NSMenu) {
        guard !rows.isEmpty else { return }
        if !menu.items.isEmpty { menu.insertItem(.separator(), at: 0) }
        for (index, row) in rows.enumerated() { menu.insertItem(row, at: index) }
    }

    /// Toggle Terminal and Chat (`palette.toggleTerminalChat`): the tab right-click's row runs it, as its key does.
    static let terminalChatToggle: ActionID = "palette.toggleTerminalChat"
}

/// Leo, 2026-11-03: "cmd t it makes it... then removes it after a second". A workspace that draws nothing maps no
/// strip, so the store's tab replacing Cmd-T's stand-in left the strip. The person acting on a pane whose workspace
/// view shows means it is on screen: it draws again, and the drift is logged (`workspace.draws`).
extension PaneController {
    func drawIfOnScreen(_ reason: StaticString) {
        guard isSuspended, let workspace, workspace.contentView.window != nil,
              !workspace.contentView.isHiddenOrHasHiddenAncestor else { return }
        Logger(subsystem: "com.cmuxterm.app.next", category: "workspace.draws").error(
            "suspended pane on screen: \(workspace.workspace.id, privacy: .public) reason=\(reason, privacy: .public)")
        if workspace.drawsNothing { workspace.followAttention() } else { resume() }
    }
}
