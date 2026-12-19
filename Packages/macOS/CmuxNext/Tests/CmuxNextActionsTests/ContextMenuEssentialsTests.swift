import AppKit
@testable import CmuxNextActions
import Testing

/// The workspace, tab and pane menus show the few rows people use, their group rows, then one
/// More submenu with everything else, then Close (Leo 2026-10-11: the twelve-row menu was "overwhelming").
@MainActor
struct ContextMenuEssentialsTests {
    /// Each top-level row as the action it runs (a choices row: its submenu's action), "More"
    /// for the More submenu, "—" for a separator.
    private func rows(_ menu: NSMenu) -> [String] {
        menu.items.map { item in
            if item.isSeparatorItem { return "—" }
            if let id = ActionRegistry.menuRun(of: item)?.id { return id.rawValue }
            if item.title == "More" { return "More" }
            if item.title == MenuFolder.options.title { return "Options" }
            return item.submenu?.items.lazy.compactMap { ActionRegistry.menuRun(of: $0)?.id.rawValue }.first ?? item.title
        }
    }

    /// Every action a menu runs, submenus included.
    private func allActions(_ menu: NSMenu) -> [String] {
        menu.items.flatMap { item in
            (ActionRegistry.menuRun(of: item).map { [$0.id.rawValue] } ?? []) + (item.submenu.map(allActions) ?? [])
        }
    }

    private func registry() -> ActionRegistry {
        let registry = ActionRegistry.standard()
        // A picker row shows only for a bound action (the app binds both).
        for id: ActionID in ["palette.workspaceColor", "moveWorkspaceToGroup", "tabGroup.addTab", "tabGroup.create"] { registry.bind(id, invoke: { _ in }) }
        registry.targetChoices = { _, kind, _ in
            switch kind {
            case .workspaceGroup: ActionTargetChoices(cases: [ActionEnumCase(value: "g1", title: "Frontend")])
            case .tabGroup: ActionTargetChoices(cases: [ActionEnumCase(value: "tg1", title: "Research")])
            default: nil
            }
        }
        return registry
    }

    private static let sidebarTrimmedActions: [ActionID] = [
        "workspace.setTheme", "workspace.setTint", "workspace.removeAllColors",
        "sidebar.density.compact", "sidebar.density.comfortable",
        // Copy Workspace ID and Copy Workspace Link came back under More > Copy (#27709, classic parity).
        "sidebar.density.expanded", "workspace.copyPath", "palette.copyWorkspaceIDAndRef", "copyWorkspaceSSHError",
        "agentChat.copyIdentifier", "workspace.showResources", "revealWorkspaceInFinder",
        "palette.openWorkspacePullRequests", "workspace.setRemoteLocalhost",
    ]

    @Test func theWorkspaceMenuShowsCuratedTopLevelRowsWithoutMore() {
        let menu = registry().makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"))
        // The group rows keep their own top-level section (Lawrence 2026-10-14: "my groups UI is lost").
        // Mark as Read and Mark as Unread follow Pin, as in classic (#44931); the App shows the one that fits the dot.
        // Menu Redesign: no Copy ▸ IDs, no Ask Chief / New Workspace Below, and no More ▸ dumpster.
        #expect(rows(menu) == ["renameWorkspace", "palette.workspaceColor", "palette.resetWorkspaceColor",
                               "palette.toggleWorkspacePin", "palette.markWorkspaceRead", "palette.markWorkspaceUnread",
                               "workspace.duplicate", "notifications.dismissHighlight", "—",
                               "moveWorkspaceToGroup", "groupSelectedWorkspaces", "removeWorkspaceFromGroup", "—",
                               "Options", "palette.copyWorkspaceLink", "—",
                               "workspace.toggleArchive", "closeWorkspace"])
        // Move to Group > Frontend names the group as a target, as the handler needs.
        let groups = menu.items.first { ActionRegistry.menuRun(of: $0.submenu?.items.first ?? NSMenuItem())?.id == "moveWorkspaceToGroup" }
        let frontend = groups?.submenu?.items.first.flatMap(ActionRegistry.menuRun(of:))
        #expect(frontend?.arguments["group"] == .target(ActionTargetRef(kind: .workspaceGroup, id: "g1")))
        #expect(menu.items.first { $0.title == MenuFolder.more.title } == nil)
        #expect(menu.items.first { $0.title == MenuFolder.copy.title } == nil)
    }

    @Test func workspaceOptionsKeepDescriptionEditingDiscoverable() throws {
        let entries = ContextMenuCatalog.shared.entries(for: .workspaceRow)
        let optionIDs = try #require(entries.compactMap { entry -> [ActionID]? in
            guard case .folder(.options, let children) = entry else { return nil }
            return ContextMenuCatalog.shared.referencedIDs(children)
        }.first)
        #expect(optionIDs.contains("editWorkspaceDescription"))
        #expect(optionIDs.contains("palette.clearWorkspaceDescription"))

        let registry = registry()
        registry.bind("editWorkspaceDescription", invoke: { _ in })
        registry.bind("palette.clearWorkspaceDescription", invoke: { _ in })
        let menu = registry.makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"))
        let options = try #require(menu.items.first { $0.title == MenuFolder.options.title }?.submenu)
        let rows = options.items.compactMap { ActionRegistry.menuRun(of: $0)?.id }
        #expect(rows.contains("editWorkspaceDescription"))
        #expect(rows.contains("palette.clearWorkspaceDescription"))
        #expect(options.items.first { ActionRegistry.menuRun(of: $0)?.id == "editWorkspaceDescription" }?.isEnabled == true)
    }

    /// Dismiss Highlight is promoted to the workspace row's top level (shown only while the row rings).
    @Test func theOneRowMenuOffersDismissHighlightAtTopLevel() {
        let target = ActionTargetRef(kind: .workspace, id: "ws")
        let one = registry().makeContextMenu(for: .workspaceRow, target: target)
        #expect(rows(one).contains("notifications.dismissHighlight"))
        #expect(one.items.first { $0.title == MenuFolder.more.title } == nil)
    }

    /// The most submenus deep a menu goes: a top-level submenu is 1, a submenu inside it 2.
    private func depth(_ menu: NSMenu) -> Int {
        menu.items.compactMap(\.submenu).map { 1 + depth($0) }.max() ?? 0
    }

    /// Both the one-row and selection workspace menus stay flat (depth <= 1), drop the `More ▸` dumpster,
    /// keep a short top level, and never repeat a row title.
    @Test(arguments: [false, true])
    func theWorkspaceMenusAreShortAndOneLevelDeep(selection: Bool) throws {
        let registry = registry()
        // Every row bound and every picker with a value: the longest menu a person can see.
        for descriptor in ActionCatalog.all { registry.bind(descriptor.id, invoke: { _ in }) }
        registry.targetChoices = { _, _, _ in ActionTargetChoices(cases: [ActionEnumCase(value: "a", title: "A")]) }
        let target = ActionTargetRef(kind: .workspace, id: "ws")
        let menu = selection
            ? registry.makeContextMenu(for: .workspaceRow, target: target, entries: ContextMenuCatalog.shared.selectionEntries(for: .workspaceRow))
            : registry.makeContextMenu(for: .workspaceRow, target: target)
        #expect(depth(menu) <= 1, "a submenu opens another submenu: \(allActions(menu))")
        #expect(menu.items.first { $0.title == MenuFolder.more.title } == nil, "workspace menu has no More dumpster")
        #expect(ContextMenuEssentials.workspaceMore.isEmpty)
        #expect(menu.items.filter { !$0.isSeparatorItem }.count <= 17, "the top level has grown: \(menu.items.map(\.title))")
        // One title per row: no two rows say the same thing.
        let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
        #expect(Set(titles).count == titles.count, "\(titles)")
    }

    /// Nothing the workspace menu stopped showing became unreachable: each row it places but no longer
    /// shows is in the command palette (#66977: "keep it in the palette").
    @Test func everyRowTheWorkspaceMenuLeavesOutIsInThePalette() {
        let shown = Set(ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: .workspaceRow)))
        let left = ActionCatalog.all.filter { descriptor in
            descriptor.surfacePlan.contextMenus.contains { $0.context == .workspaceRow } && !shown.contains(descriptor.id)
        }
        #expect(left.contains { $0.id == "notifications.setWorkspaceSound" }, "Notification Sound ▸ is back in the row menu")
        for descriptor in left {
            #expect(descriptor.surfacePlan.palette.isOffered, "\(descriptor.id) left the row menu but is not in the palette")
        }
    }

    /// #44931: the row right after Pin is Mark as Read on a row with an unread dot, else Mark as Unread (classic's pair),
    /// and it shows classic's Toggle Unread key, Option-Command-U, which the person can rebind.
    @Test func markAsReadOrUnreadFollowsPinWithClassicsKey() throws {
        let registry = registry()
        var unread: Set<String> = []
        for id: ActionID in ["palette.markWorkspaceRead", "palette.markWorkspaceUnread", "toggleUnread"] { registry.bind(id, invoke: { _ in }) }
        ActionTargetVisibility.showOne("palette.markWorkspaceRead", else: "palette.markWorkspaceUnread", in: registry) {
            $0.target.map { unread.contains($0.id) } ?? false
        }
        #expect(registry.effectiveShortcut(for: "toggleUnread") == Shortcut("u", modifiers: [.option, .command]))
        func rowAfterPin(_ workspace: String) throws -> NSMenuItem {
            let menu = registry.makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: workspace))
            let pin = try #require(menu.items.firstIndex { ActionRegistry.menuRun(of: $0)?.id == "palette.toggleWorkspacePin" })
            let ids = allActions(menu)
            #expect(ids.filter { $0.hasPrefix("palette.markWorkspace") }.count == 1, "\(ids)")
            return menu.items[pin + 1]
        }
        unread = ["dot"]
        let read = try rowAfterPin("dot")
        #expect(ActionRegistry.menuRun(of: read)?.id == "palette.markWorkspaceRead")
        #expect(read.keyEquivalent == "u" && read.keyEquivalentModifierMask == [.option, .command])
        let mark = try rowAfterPin("plain")
        #expect(ActionRegistry.menuRun(of: mark)?.id == "palette.markWorkspaceUnread")
        #expect(mark.keyEquivalent == "u" && mark.keyEquivalentModifierMask == [.option, .command])
        registry.setShortcutOverride(Shortcut("u", modifiers: [.control, .option]), for: "toggleUnread")
        #expect(try rowAfterPin("plain").keyEquivalentModifierMask == [.control, .option], "a rebound Toggle Unread shows its new key")
    }

    /// Workspace and tab menus inline their Copy Link row directly without a `Copy ▸` IDs folder or `More ▸`
    /// dumpster; the pane menu has neither. Copy IDs stay in the command palette.
    @Test(arguments: [
        (ActionMenuContext.workspaceRow, ActionTargetKind.workspace, "palette.copyWorkspaceLink" as String?, "palette.copyWorkspaceID"),
        (.tab, .tab, "palette.copySurfaceLink", "palette.copySurfaceID"),
        (.pane, .pane, nil, "palette.copyPaneID"),
    ] as [(ActionMenuContext, ActionTargetKind, String?, String)])
    func objectMenusInlineCopyLinkWithoutCopyIDsFolder(context: ActionMenuContext, kind: ActionTargetKind, inlineLink: String?, droppedID: String) {
        let menu = registry().makeContextMenu(for: context, target: ActionTargetRef(kind: kind, id: "x"))
        #expect(menu.items.first { $0.title == MenuFolder.copy.title } == nil, "\(context) should not have a Copy ▸ folder")
        #expect(menu.items.first { $0.title == MenuFolder.more.title } == nil, "\(context) should not have a More ▸ folder")
        if let inlineLink {
            #expect(rows(menu).contains(inlineLink), "\(context) should inline \(inlineLink)")
        }
        #expect(!allActions(menu).contains(droppedID), "\(context) should not show \(droppedID)")
    }

    /// A selection's menu has no Copy or More folder.
    @Test func theSelectionMenuHasNoCopyFolder() {
        let entries = ContextMenuCatalog.shared.selectionEntries(for: .workspaceRow)
        let menu = registry().makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"), entries: entries)
        #expect(menu.items.first { $0.title == MenuFolder.more.title } == nil)
        #expect(menu.items.first { $0.title == MenuFolder.copy.title } == nil)
        #expect(!allActions(menu).contains("palette.copyWorkspaceLink"))
    }

    /// Leo 2026-10-23: "I don't think anybody actually looks at most of the, like, row settings
    /// ... obviously don't remove things from being searchable in the command palette". The row's
    /// menu drops the global, copy and diagnostic long tail; the palette and the sidebar
    /// background menu keep them (SidebarMenuPaletteReachabilityTests).
    @Test func theWorkspaceRowMenuDropsTheGlobalAndDiagnosticLongTail() {
        let ids = Set(ContextMenuCatalog.shared.referencedIDs(ContextMenuCatalog.shared.entries(for: .workspaceRow)))
        for id in Self.sidebarTrimmedActions {
            #expect(!ids.contains(id), "\(id) is still in the workspace row menu")
        }
    }

    /// A menu opened on one of several selected rows is Chrome's menu for several tabs (Leo
    /// 2026-10-20): Group Selected Workspaces; Duplicate, Move ▸, Pin, Mute;
    /// Archive, Close, Close Other and Close Below; then Reopen Closed. No More ▸ dumpster.
    @Test func theSelectionMenuFollowsChromesMenuForSeveralTabs() {
        let entries = ContextMenuCatalog.shared.selectionEntries(for: .workspaceRow)
        let menu = registry().makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"), entries: entries)
        let shown = rows(menu)
        #expect(shown == ["palette.workspaceColor", "palette.resetWorkspaceColor", "groupSelectedWorkspaces", "—",
                          "workspace.duplicate", "moveWorkspaceToWindow", "palette.toggleWorkspacePin", "workspace.toggleAudioMute", "—",
                          "workspace.toggleArchive", "closeWorkspace", "palette.closeOtherWorkspaces", "palette.closeWorkspacesBelow", "—",
                          "reopenClosedWorkspace"])
        #expect(shown.filter { $0 != "—" }.count <= 13)
        #expect(menu.items.first { $0.title == MenuFolder.more.title } == nil)
    }

    /// A one-row menu has no More ▸ dumpster; Reopen Closed Workspace stays in the selection menu and palette.
    @Test func theOneRowMenuLeavesReopenClosedToSelectionAndPalette() {
        let menu = registry().makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"))
        #expect(!allActions(menu).contains("reopenClosedWorkspace"))
    }

    /// The selection menu's rows say they act on every selected workspace, each way of a toggle.
    @Test func theSelectionMenuNamesItsRowsForTheSelection() {
        let entries = ContextMenuCatalog.shared.selectionEntries(for: .workspaceRow)
        func titles(pins: Bool, mutes: Bool) -> [ActionID: String] {
            let menu = registry().makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"), entries: entries)
                .namingWorkspaceSelection(pins: pins, mutes: mutes)
            return Dictionary(menu.items.compactMap { item in ActionRegistry.menuRun(of: item).map { ($0.id, item.title) } }) { first, _ in first }
        }
        let on = titles(pins: true, mutes: true), off = titles(pins: false, mutes: false)
        for id: ActionID in ["workspace.duplicate", "palette.toggleWorkspacePin", "workspace.toggleAudioMute"] {
            #expect(on[id] == NSMenu.workspaceSelectionTitle(id, pins: true, mutes: true), "\(id)")
        }
        #expect(on["palette.toggleWorkspacePin"] != off["palette.toggleWorkspacePin"])
        #expect(on["workspace.toggleAudioMute"] != off["workspace.toggleAudioMute"])
        // A row with no selection wording keeps the action's title.
        #expect(NSMenu.workspaceSelectionTitle("groupSelectedWorkspaces", pins: true, mutes: true) == nil)
        #expect(on["groupSelectedWorkspaces"] == registry().title(for: "groupSelectedWorkspaces"))
    }

    /// A row that only says it is not in this version never ships.
    @Test func noMenuOffersCustomWorkspaceColor() {
        let registry = registry()
        #expect(registry.descriptor(for: "palette.workspaceCustomColor") == nil)
        let menu = registry.makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"))
        #expect(!allActions(menu).contains("palette.workspaceCustomColor"))
    }

    @Test func theTabAndPaneMenusKeepTheirFrequentRows() {
        let registry = registry()
        let tab = rows(registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: "t")))
        #expect(tab.suffix(5) == ["palette.copySurfaceLink", "—", "closeTab", "closeOtherTabsInPane", "closeTabsToRight"])
        // The group rows stay at the top level (Lawrence 2026-10-14, "my groups UI is lost"; check-group-menus.py).
        #expect(["tabGroup.create", "tabGroup.addTab", "tabGroup.removeTab"].allSatisfy(tab.contains))
        #expect(tab.contains("renameTab") && tab.contains("palette.toggleTabPin"))
        #expect(!tab.contains("More"))
        let pane = rows(registry.makeContextMenu(for: .pane, target: ActionTargetRef(kind: .pane, id: "p")))
        #expect(pane == ["splitRight", "splitDown", "—", "toggleSplitZoom", "equalizeSplits", "renamePane", "—", "palette.copyPaneLink", "—", "closePane"])
    }

    /// Each object menu's Copy Link names the object it copies (Leo, 2026-12-06: "PANE COPY PANE LINK WORKSPACE
    /// COPY WORKSPACE LINK"; Rust `copy_links`), and an agent chat tab's reads Copy Chat Link.
    @Test func copyLinkRowsAreNamedForTheirObject() throws {
        let registry = registry()
        func title(_ menu: NSMenu, _ id: ActionID) -> String? {
            menu.items.first { ActionRegistry.menuRun(of: $0)?.id == id }?.title
        }
        let workspace = registry.makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"))
        #expect(title(workspace, "palette.copyWorkspaceLink") == "Copy Workspace Link")
        let tab = registry.makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: "t"))
        #expect(title(tab, "palette.copySurfaceLink") == "Copy Tab Link")
        #expect(title(tab, "palette.copyPaneLink") == nil)
        let pane = registry.makeContextMenu(for: .pane, target: ActionTargetRef(kind: .pane, id: "p"))
        #expect(title(pane, "palette.copyPaneLink") == "Copy Pane Link")
        #expect(title(pane, "palette.copySurfaceLink") == nil)
        #expect(title(tab.namingAgentChatLink(), "palette.copySurfaceLink") == "Copy Chat Link")
    }

    /// Add Tab to Group opens a submenu that ends with Add Tab to New Group, so a tab with no other group to
    /// join can still be grouped from it (Leo 2026-11-30, ask-19154153e8: "you cant group horizontal tabs").
    @Test func addTabToGroupEndsWithNewGroupEvenWithNoGroups() throws {
        let menus = registry()
        let target = ActionTargetRef(kind: .tab, id: "t")
        let listed = try #require(menus.makeContextMenu(for: .tab, target: target).items.first { $0.submenu?.items.contains { ActionRegistry.menuRun(of: $0)?.id == "tabGroup.addTab" } == true }?.submenu)
        #expect(listed.items.compactMap { ActionRegistry.menuRun(of: $0)?.id.rawValue } == ["tabGroup.addTab", "tabGroup.create"])
        menus.targetChoices = { _, _, _ in ActionTargetChoices(cases: []) }
        let empty = try #require(menus.makeContextMenu(for: .tab, target: target).items.first { $0.submenu?.items.contains { ActionRegistry.menuRun(of: $0)?.id == "tabGroup.create" } == true }?.submenu)
        #expect(empty.items.compactMap { ActionRegistry.menuRun(of: $0)?.id.rawValue } == ["tabGroup.create"])
        menus.targetChoices = nil
        #expect(menus.makeContextMenu(for: .tab, target: target).items.contains { $0.submenu?.items.contains { ActionRegistry.menuRun(of: $0)?.id == "tabGroup.create" } == true })
    }

    /// Concise tab menu with no Copy ▸ IDs, no 12-direction Move ▸, and no More ▸ dumpster.
    @Test func theTabMenuFollowsChromesOrder() {
        let menu = registry().makeContextMenu(for: .tab, target: ActionTargetRef(kind: .tab, id: "t"))
        let tab = rows(menu)
        let hasConnectedDevices = ActionCatalog.all.contains { $0.id == "terminal.connectedDevices" }
        var expected = [
            "newTab.toRight", "—",
            "duplicateTab", "reloadTab", "renameTab", "palette.toggleTabPin", "toggleTabAudioMute",
        ]
        if hasConnectedDevices { expected.append("terminal.connectedDevices") }
        expected += [
            "—",
            "tabGroup.create", "tabGroup.addTab", "tabGroup.removeTab", "tab.moveToNewWindow", "—",
            "palette.copySurfaceLink", "—",
            "closeTab", "closeOtherTabsInPane", "closeTabsToRight",
        ]
        #expect(tab == expected)
        #expect(menu.items.first { $0.title == MenuFolder.more.title } == nil)
        #expect(menu.items.first { $0.title == MenuFolder.copy.title } == nil)
    }
}

/// Every right-click row shows its action's icon, as Chrome's menus do (Leo 2026-10-20), and a
/// folder its own; an action with only the catalog's placeholder symbol shows none.
@MainActor
struct ContextMenuIconTests {
    @Test func theWorkspaceMenusRowsAndFoldersHaveIcons() throws {
        let registry = ActionRegistry.standard()
        registry.bind("moveWorkspaceToGroup", invoke: { _ in })
        let menu = registry.makeContextMenu(for: .workspaceRow, target: ActionTargetRef(kind: .workspace, id: "ws"))
        let rows = menu.items.filter { !$0.isSeparatorItem }
        #expect(!rows.isEmpty)
        for item in rows {
            #expect(item.image != nil, "\(item.title) has no icon")
            #expect(item.image?.isTemplate != false, "\(item.title)'s icon takes the row's ink")
        }
        #expect(ActionRegistry.menuIcon("command") == nil)
        #expect(ActionRegistry.menuIcon("pin") != nil)
    }
}
