#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// Saved tab groups (Reopen / Delete Saved Tab Group…) and the tab and card menus.
extension WorkspaceTabsSource {
    // MARK: Saved tab groups (Reopen / Delete Saved Tab Group…)

    /// Reopen Saved Tab Group… or Delete Saved Tab Group…: the chooser that is open, with the
    /// Mac's saved groups and the tab whose pane a reopened group goes to.
    public struct SavedGroupsChooser: Identifiable {
        public let action: SavedTabGroupAction
        public let tab: WorkspaceTab
        public var groups: [SavedTabGroup]
        public var id: String { action.rawValue }
    }


    /// Reads the Mac's saved groups and opens the chooser (a line instead when it has none).
    public func openSavedGroups(_ action: SavedTabGroupAction, from id: TabsKitTab.ID) async {
        guard let workspace, let creator, let tab = workspaceTab(id) else { return }
        do {
            let groups = try await creator.backend.savedTabGroups(on: workspace.macID)
            if groups.isEmpty { return show(String(localized: "mobile.workspaces.toast.noSavedGroups", defaultValue: "No saved tab groups on \(macName). Pin Group saves one.", bundle: .module), symbol: ToastSymbol.info) }
            savedGroupsChooser = SavedGroupsChooser(action: action, tab: tab, groups: groups)
        } catch {
            savedGroupFailed(error, action)
        }
    }

    /// Reopen Saved Tab Group…: the Mac reopens it in this tab's pane; its tabs arrive with
    /// the Mac's list.
    public func reopenSaved(_ saved: SavedTabGroup, besides id: TabsKitTab.ID) async {
        savedGroupsChooser = nil
        guard let workspace, let creator, let tab = workspaceTab(id) else { return }
        if saved.isOpen { return show(SavedTabGroupAction.alreadyOpen) }
        do {
            try await creator.backend.reopenSavedTabGroup(saved, besides: tab, in: workspace)
            show(String(localized: "mobile.workspaces.toast.reopened", defaultValue: "Reopened \(saved.displayName).", bundle: .module), symbol: ToastSymbol.done)
            CmuxMobileTheme.standard.haptics.success()
        } catch {
            savedGroupFailed(error, .reopen)
        }
    }

    /// Delete Saved Tab Group…: the record goes on the Mac; an open group stays, unpinned (the
    /// Mac's list says so).
    public func deleteSaved(_ saved: SavedTabGroup) async {
        savedGroupsChooser = nil
        guard let workspace, let creator else { return }
        do {
            try await creator.backend.deleteSavedTabGroup(saved, on: workspace.macID)
            show(String(localized: "mobile.workspaces.toast.deleted", defaultValue: "Deleted \(saved.displayName).", bundle: .module), symbol: ToastSymbol.done)
        } catch {
            savedGroupFailed(error, .delete)
        }
    }

    func savedGroupFailed(_ error: any Error, _ action: SavedTabGroupAction) {
        if let error = error as? WorkspaceCreationError, error.isForPerson {
            show(named(error.message))
        } else if TabNotice.cause(of: Self.message(error)) == .gone {
            show(SavedTabGroupAction.gone)
        } else {
            show(TabNotice(action: .group(action.title), macName: macName, reason: Self.message(error)))
        }
        CmuxMobileTheme.standard.haptics.error()
    }

    /// The Mac's palette rows for saved groups, in the page menu (the Mac targets the pane).
    func savedGroupItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        return [
            TabsKitMenuItem(id: SavedTabGroupAction.reopen.menuID, title: SavedTabGroupAction.reopen.title, systemImage: "bookmark.fill") { [weak self] in
                Task { await self?.openSavedGroups(.reopen, from: tab.id) }
            },
            TabsKitMenuItem(id: SavedTabGroupAction.delete.menuID, title: SavedTabGroupAction.delete.title, systemImage: "trash") { [weak self] in
                Task { await self?.openSavedGroups(.delete, from: tab.id) }
            },
        ]
    }

    /// A refusal: the phone's or the Mac's own sentence when it is written for the person,
    /// else one short line ("Couldn't fork Claude.").
    func show(_ error: any Error, doing verb: TabNotice.Verb, _ title: String) {
        show(error, failing: .other(verb: verb, title: title))
    }

    /// The same for any toast action, including ones with no named target ("Couldn't resize the pane.").
    func show(_ error: any Error, failing action: TabNotice.Action) {
        if let error = error as? WorkspaceCreationError, error.isForPerson {
            show(named(error.message))
        } else {
            show(TabNotice(action: action, macName: macName, reason: Self.message(error)))
        }
        CmuxMobileTheme.standard.haptics.error()
    }

    /// The Mac's New Tab rows on a tab: New Tab to the Right and of the Same Kind (its tab
    /// menu), at Start and at End (its palette). A phone tab is the Mac's to open.
    func newTabItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs, tab.kind != .simulator else { return [] }
        let symbols: [NewTabPosition: String] = [.afterCurrent: "plus.square", .sameKind: "square.on.square.dashed",
                                                 .start: "backward.end", .end: "forward.end"]
        return [NewTabPosition.afterCurrent, .sameKind, .start, .end].map { position in
            TabsKitMenuItem(id: "tab.new.\(position.rawValue)", title: position.title, systemImage: symbols[position] ?? "plus") { [weak self] in
                Task { await self?.newTab(besides: tab.id, at: position) }
            }
        }
    }

    /// The Mac's Copy rows on a tab: Copy Tab Link, Copy Tab ID, Copy Pane Link, Copy Pane ID
    /// and Copy IDs, each only when the Mac sent the id it writes.
    func copyItems(_ tab: WorkspaceTab, in workspace: Workspace) -> [TabsKitMenuItem] {
        let rows: [(title: String, symbol: String, text: String?)] = [
            ("Copy Tab Link", "link", tab.copyLinkText),
            ("Copy Tab ID", "number", tab.copyIDText),
            ("Copy Pane Link", "link.circle", tab.copyPaneLinkText),
            ("Copy Pane ID", "number.square", tab.copyPaneIDText),
            ("Copy IDs", "number.circle", tab.copyIDsText(in: workspace)),
        ]
        return rows.compactMap { row -> TabsKitMenuItem? in
            guard let text = row.text else { return nil }
            return TabsKitMenuItem(title: row.title, systemImage: row.symbol) { UIPasteboard.general.string = text }
        }
    }

    /// The Mac's tab menu, top rows: Rename Tab…, Clear Tab Name (a named tab), Pin Tab or
    /// Unpin Tab, Duplicate Tab.
    func editItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        let clear = tab.hasCustomName == true
            ? [TabsKitMenuItem(id: "Clear Tab Name", title: String(localized: "Clear Tab Name", bundle: .module), systemImage: "pencil.slash") { [weak self] in Task { await self?.clearName(tab.id) } }]
            : []
        return [
            TabsKitMenuItem(id: "Rename Tab…", title: String(localized: "Rename Tab…", bundle: .module), systemImage: "pencil") { [weak self] in self?.startRename(tab.id) },
        ] + clear + [
            TabsKitMenuItem(title: tab.isPinned ? String(localized: "Unpin Tab", bundle: .module) : String(localized: "Pin Tab", bundle: .module), systemImage: tab.isPinned ? "pin.slash" : "pin") { [weak self] in
                Task { await self?.setPinned(tab.id, !tab.isPinned) }
            },
            TabsKitMenuItem(id: "Duplicate Tab", title: String(localized: "Duplicate Tab", bundle: .module), systemImage: "plus.square.on.square") { [weak self] in
                Task { await self?.duplicate(tab.id) }
            },
        ]
    }

    /// The Mac's group section (New Tab Group, Add Tab to Group…, Remove Tab from Group),
    /// then the tab's group itself, whose actions the Mac puts on the group's chip.
    func groupItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        var items: [TabsKitMenuItem] = []
        if let group = tab.group {
            items.append(TabsKitMenuItem(id: TabGroupEdit.remove.menuID, title: TabGroupEdit.remove.title, systemImage: "rectangle.badge.minus") { [weak self] in
                Task { await self?.editGroup(.remove, tab.id) }
            })
            items.append(TabsKitMenuItem(id: "tab-group-actions", title: PlainCopy.tabGroupMenu(group.displayName), systemImage: "folder") { [weak self] in
                self?.route = .tabGroup(group.id)
            })
        } else if !tab.isPinned {
            items.append(TabsKitMenuItem(id: TabGroupEdit.create.menuID, title: TabGroupEdit.create.title, systemImage: "rectangle.badge.plus") { [weak self] in
                Task { await self?.editGroup(.create, tab.id) }
            })
            if !groups(besides: tab).isEmpty {
                items.append(TabsKitMenuItem(id: TabGroupEdit.add(group: "").menuID, title: TabGroupEdit.add(group: "").title, systemImage: "rectangle.stack.badge.plus") { [weak self] in
                    self?.addingToGroupTab = tab
                })
            }
        }
        return items
    }

    /// Move Tab to Workspace… (another workspace on this Mac) and Move Tab to New Workspace.
    /// Home's tabs stay in Home: as the Mac (`TabPromotion`), a Home tab's menu leaves out the
    /// promotion Move Tab to New Workspace, and keeps Move Tab to Workspace….
    func moveItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        var items: [TabsKitMenuItem] = []
        if !otherWorkspaces.isEmpty {
            items.append(TabsKitMenuItem(id: "Move Tab to Workspace…", title: String(localized: "Move Tab to Workspace…", bundle: .module), systemImage: "arrow.right.square") { [weak self] in
                self?.movingTab = tab
            })
        }
        if workspace?.isHome == true { return items }
        items.append(TabsKitMenuItem(id: "Move Tab to New Workspace", title: String(localized: "Move Tab to New Workspace", bundle: .module), systemImage: "rectangle.portrait.and.arrow.right") { [weak self] in
            Task { await self?.move(tab.id, to: nil) }
        })
        return items
    }

    /// The card's long-press menu: the Mac's top tab rows and its group rows. TabsKit adds
    /// Close Tab and Close Other Tabs itself; the moves (the Mac's More) are in the page menu,
    /// which has room for them.
    public func cardMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        guard let tab = workspaceTab(kit.id) else { return [] }
        return [editItems(tab), groupItems(tab), sideCloseItems(tab)].filter { !$0.isEmpty }
    }

    /// Close Tabs to the Left / to the Right (the Mac's tab menu), each only when it has a tab
    /// to close.
    func sideCloseItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        // Home's tabs never close (the Mac's `isClosable`).
        guard canEditTabs, let workspace, !workspace.isHome else { return [] }
        return [true, false].compactMap { left in
            guard !Self.closedBySide(of: tab, left: left, in: workspace.tabs).isEmpty else { return nil }
            return TabsKitMenuItem(title: left ? Self.closeLeftTitle : Self.closeRightTitle,
                                   systemImage: left ? "arrow.left.to.line.compact" : "arrow.right.to.line.compact",
                                   isDestructive: true) { [weak self] in
                Task { await self?.closeSide(of: tab.id, left: left) }
            }
        }
    }

    /// The Mac's Toggle Prompt Queueing: on, a message sent while the agent works waits for the
    /// turn; off, it steers the turn now (acpmux `_meta.acpmux.steer`). One choice for every chat,
    /// as on the Mac (Settings → Composer shows it too).
    static func queueingItem(_ defaults: UserDefaults = .standard) -> TabsKitMenuItem {
        let queueing = !CmuxMobilePreferences.steersFollowUps(defaults)
        return TabsKitMenuItem(id: "chat.toggleQueueing", title: queueing ? String(localized: "Turn Off Prompt Queueing", bundle: .module) : String(localized: "Turn On Prompt Queueing", bundle: .module),
                               systemImage: queueing ? "tray.full" : "tray") {
            CmuxMobilePreferences.setQueueing(!queueing, defaults)
            CmuxMobileTheme.standard.haptics.selection()
        }
    }

    /// The Mac's titles (`action.closeTabsToLeft`, `action.closeTabsToRight`).
    public static let closeLeftTitle = "Close Tabs to the Left"
    public static let closeRightTitle = "Close Tabs to the Right"

    /// Mention in Chief… for `tab`, while the shell can message the Chief and the Mac named the tab.
    func messageItems(_ tab: WorkspaceTab, in workspace: Workspace) -> [TabsKitMenuItem] {
        guard ChiefMessenger.shared.isAvailable, let subject = ChiefMessageAbout(tab: tab, in: workspace) else { return [] }
        return [TabsKitMenuItem(id: "tab.messageAbout", title: ChiefMessageAbout.menuTitle, systemImage: "paperplane") {
            ChiefMessenger.shared.messageAbout(subject)
        }]
    }

    /// Every action for the tab, grouped: the page menu with no drawer beside it, and the command
    /// palette's rows for the tab (`paletteActions()`). The tab's drawer lists about half of these
    /// (`drawerMenu(for:)`); a row that left the drawer is still here, so the palette finds it.
    public func pageMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        if kit.id == Self.screenSharingTabID { return screenSharingPageMenu }
        guard let workspace, let tab = workspaceTab(kit.id) else { return [] }
        let edit = editItems(tab) + newTabItems(tab) + groupItems(tab) + moveItems(tab) + savedGroupItems(tab)
        // Mention in Chief… (the Mac's tab and chat row action): Chief opens with a link to this
        // tab in its message box; the Copy rows.
        // Command Palette…: every row of these menus, searchable (Cmd-Shift-P, Cmd-K).
        // No Panes or Screens rows: hidden until those pages are redesigned (Aziz, 2026-12-06).
        let layoutPages = paletteItems + messageItems(tab, in: workspace) + copyItems(tab, in: workspace)
        let close = TabsKitMenuItem(id: "Close Tab", title: String(localized: "Close Tab", bundle: .module), systemImage: "xmark", isDestructive: true) { [weak self] in Task { _ = await self?.close(kit.id) } }
        let closes = [close] + sideCloseItems(tab)
        let leave = TabsKitMenuItem(id: "All Workspaces", title: String(localized: "All Workspaces", bundle: .module), systemImage: "square.stack.3d.up") { [weak self] in self?.leaveForList(.show) }
        // The Mac's Reveal Workspace in Sidebar: back to the list, this workspace's row shown and flashed.
        let reveal = TabsKitMenuItem(id: "workspace.reveal", title: String(localized: "Reveal in Workspaces List", bundle: .module), systemImage: "scope") { [weak self] in
            guard let self else { return }
            self.store.requestReveal(self.workspaceID)
            self.leaveForList(.show)
        }
        switch tab.kind {
        case .agent:
            let store = chatStore(tab, workspace)
            let surface = surface(tab.id)
            return [
                terminalChatItems(tab, in: workspace),
                [
                    TabsKitMenuItem(id: "Agent Edits", title: String(localized: "Agent Edits", bundle: .module), systemImage: "plus.forwardslash.minus",
                                    isEnabled: AgentChatSurface.hasAgentEdits(store)) { surface.openAllChanges(of: store) },
                    TabsKitMenuItem(id: "Files and Artifacts", title: String(localized: "Files and Artifacts", bundle: .module), systemImage: "folder") { surface.showArtifacts = true },
                    TabsKitMenuItem(id: "chat.sessionInfo", title: String(localized: "Session Info", bundle: .module), systemImage: "info.circle") { surface.parityRoute = .sessionInfo },
                    // The Mac's Copy rows (Agent Name, Session ID, Harness Session ID, Conversation as
                    // Markdown, Session Details, Working Directory, Chat Host), one sheet for the menu.
                    TabsKitMenuItem(id: "chat.copy", title: String(localized: "Copy…", bundle: .module), systemImage: "doc.on.doc") { surface.showCopyChoices = true },
                ],
                [
                    TabsKitMenuItem(id: Self.subagentsItemID, title: store.subagents.isEmpty ? String(localized: "Subagents", bundle: .module)
                                        : "\(String(localized: "Subagents", bundle: .module)) (\(store.subagents.count))",
                                    systemImage: "person.2.wave.2") { surface.parityRoute = .subagents },
                ] + (store.source.supportsCheckpoints
                    ? [TabsKitMenuItem(id: "Checkpoints", title: String(localized: "Checkpoints", bundle: .module), systemImage: "clock.arrow.circlepath") { surface.parityRoute = .checkpoints }]
                    : []) + [
                    TabsKitMenuItem(id: "Continue in…", title: String(localized: "Continue in…", bundle: .module), systemImage: "arrow.triangle.branch") { surface.parityRoute = .handoff },
                ] + chatItems(tab) + muteItems(tab),
                [
                    TabsKitMenuItem(id: "Find in Chat…", title: String(localized: "Find in Chat…", bundle: .module), systemImage: "magnifyingglass", isEnabled: !store.turns.isEmpty) {
                        surface.openFind()
                    },
                    TabsKitMenuItem(id: "chat.jumpToTurn", title: String(localized: "Jump to Turn…", bundle: .module), systemImage: "arrow.up.arrow.down", isEnabled: !store.turns.isEmpty) {
                        surface.openTurnNavigator()
                    },
                    TabsKitMenuItem(id: "chat.textAndWidth", title: String(localized: "Text and Width…", bundle: .module), systemImage: "textformat.size") {
                        surface.showDisplaySettings = true
                    },
                    Self.queueingItem(),
                ] + (canEditTabs && chatsBackend != nil
                    ? [TabsKitMenuItem(id: "Open Chat Folder in Terminal", title: String(localized: "Open Chat Folder in Terminal", bundle: .module), systemImage: "apple.terminal") { [weak self] in
                        Task { await self?.openChatFolderInTerminal(tab.id) }
                    }] : []) + chatsItems,
                layoutPages,
                edit,
                [leave, reveal],
                [
                    TabsKitMenuItem(id: "Stop Agent", title: String(localized: "Stop Agent", bundle: .module), systemImage: "stop.circle", isEnabled: store.isRunning, isDestructive: true) { store.cancel() },
                ] + closes,
            ].filter { !$0.isEmpty }
        case .terminal:
            let own = terminal.actions(for: tab, in: workspace).map { action in
                TabsKitMenuItem(title: action.title, systemImage: action.systemImage, isEnabled: action.isEnabled,
                                isDestructive: action.isDestructive) { action.perform() }
            }
            let copy = TabsKitMenuItem(id: "Copy Directory", title: String(localized: "Copy Directory", bundle: .module), systemImage: "doc.on.doc") { UIPasteboard.general.string = tab.subtitle ?? workspace.directory }
            // The Mac shows Restart Shell Here only on a tab whose shell ended.
            let restart = showsEndedShell(tab) && canEditTabs
                ? [TabsKitMenuItem(title: Self.restartShellTitle, systemImage: "arrow.counterclockwise") { [weak self] in
                    Task { await self?.restartShell(tab.id) }
                }] : []
            // Files and Links, Paste, Find, Clear, Scroll to Bottom | Copy Directory | chats,
            // palette, Mention in Chief… and Copy rows, edit rows | the close rows: no
            // "All Workspaces" (Back leaves the workspace; design/terminal P1). Show Chat / Show
            // Terminal leads on half of a pair, as the Mac's tab right-click leads with Toggle.
            return [terminalChatItems(tab, in: workspace), restart, own, [copy], chatsItems, layoutPages, edit, [reveal], closes]
                .filter { !$0.isEmpty }
        case .browser:
            let model = browser(tab)
            let streamedPage = model as? StreamedBrowserModel
            // Open in Safari: the page's web address on this iPhone (the Mac's Open in Default Browser).
            let web = model.url.flatMap { ["http", "https"].contains($0.scheme?.lowercased() ?? "") ? $0 : nil }
            // Linked: the page is the Mac's, mirrored; Open on iPhone loads it here instead.
            let placement: [TabsKitMenuItem] = nativeBrowser(tab) != nil
                ? !canMirror(tab) ? [] : [TabsKitMenuItem(id: "browser.mirrorFromMac", title: PlainCopy.mirrorFrom(macName), systemImage: "macbook") { [weak self] in
                    self?.mirrorFromMac(tab.id)
                }]
                : canOpenOnPhone(tab)
                ? [TabsKitMenuItem(id: "browser.openOnPhone", title: PlainCopy.openOn(CmuxMobileDevice.name), systemImage: CmuxMobileDevice.symbol) { [weak self] in
                    self?.openOnPhone(tab.id)
                }]
                : []
            return [
                [
                    TabsKitMenuItem(id: "Copy Link", title: String(localized: "Copy Link", bundle: .module), systemImage: "link", isEnabled: model.url != nil) { UIPasteboard.general.url = model.url },
                    TabsKitMenuItem(title: Self.reloadTitle, systemImage: "arrow.clockwise") { model.reloadOrStop() },
                ] + (streamedPage.map { page in
                    [
                        TabsKitMenuItem(id: "Hard Reload", title: String(localized: "Hard Reload", bundle: .module), systemImage: "arrow.clockwise.circle") { page.hardReload() },
                        // The Mac's Find… (Cmd-F): the find bar over the page; the Mac's browser finds.
                        TabsKitMenuItem(id: "browser.find", title: String(localized: "Find…", bundle: .module), systemImage: "magnifyingglass") { page.showFind() },
                    ]
                } ?? []) + [
                    TabsKitMenuItem(id: "Open in Safari", title: String(localized: "Open in Safari", bundle: .module), systemImage: "safari", isEnabled: web != nil) {
                        if let web { UIApplication.shared.open(web) }
                    },
                ],
                placement,
                chatsItems,
                layoutPages,
                edit,
                [leave, reveal],
                closes,
            ].filter { !$0.isEmpty }
        case .simulator:
            let model = simulator(tab)
            return [
                [
                    TabsKitMenuItem(id: "Home", title: String(localized: "Home", bundle: .module), systemImage: "circle", isEnabled: model != nil) { model?.pressButton("home") },
                    TabsKitMenuItem(id: "Lock", title: String(localized: "Lock", bundle: .module), systemImage: "lock", isEnabled: model != nil) { model?.pressButton("lock") },
                ],
                layoutPages,
                edit,
                [leave, reveal],
                closes,
            ].filter { !$0.isEmpty }
        }
    }

    // MARK: The tab's drawer, out of its chip

    static let subagentsItemID = "chat.subagents"
    /// A web page's Reload row (its title is its identifier).
    static let reloadTitle = "Reload"

    /// The tab's menu as its drawer lists it (and the page menu beside the drawer, which shows the
    /// drawer's rows): `pageMenu(for:)` with rows taken out and nothing else changed (Aziz,
    /// 2026-12-05: "keep only valuable ones and cut the item count by about half"; 2026-12-07: "i
    /// just wanted you to do trimming, not to change the look of things"). The rows that stay keep
    /// their order, their groups, their titles and their glyphs; the rows that left are still rows
    /// of the command palette, which the drawer's own Command Palette… row opens. What left, and why:
    ///
    /// - Said twice on the screen: All Workspaces (Back), the four New Tab rows (the strip's +),
    ///   Stop Agent (the composer's stop button), Send Text… (the terminal's composer), Scroll to
    ///   Top / Bottom (a drag, and the page's own jump button).
    /// - About the workspace or the app, not this tab: Search Agent Chats, Reopen / Delete Saved
    ///   Tab Group…, Turn On / Off Prompt Queueing (Settings › Composer), Reveal in Workspaces
    ///   List, Open Chat Folder in Terminal.
    /// - Plumbing: Copy Tab Link, Copy Tab ID, Copy Pane Link, Copy Pane ID, Copy IDs, Copy
    ///   Directory.
    /// - Rare from a phone: Jump to Turn…, Text and Width…, Select All, Move Tab to New Workspace
    ///   (Move Tab to Workspace… stays), Close Tabs to the Left / Right (also on a card in the
    ///   grid), an agent tab's Duplicate Tab (Fork Conversation… copies a chat).
    /// - Only where it has something to show: Subagents with one or more.
    ///
    /// A row `pageMenu(for:)` gains later is a palette row until its identifier is added here.
    func drawerMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        guard let workspace, let tab = workspaceTab(kit.id) else { return pageMenu(for: kit) }
        let kept = drawerRows(tab, in: workspace)
        return pageMenu(for: kit).map { group in group.filter { kept.contains($0.id) } }.filter { !$0.isEmpty }
    }

    /// The identifiers of the rows of `pageMenu(for:)` the tab's drawer keeps.
    func drawerRows(_ tab: WorkspaceTab, in workspace: Workspace) -> Set<String> {
        // Every kind: the palette, Mention in Chief…, the tab's name and pin, its group, one move,
        // Close Tab; Show Chat / Show Terminal on half of a pair.
        var kept: Set<String> = [
            "tab.toggleTerminalChat", Self.paletteItemID, "tab.messageAbout", "Rename Tab…", "Clear Tab Name", "Pin Tab", "Unpin Tab",
            TabGroupEdit.create.menuID, TabGroupEdit.add(group: "").menuID, TabGroupEdit.remove.menuID, "tab-group-actions",
            "Move Tab to Workspace…", "Close Tab",
        ]
        switch tab.kind {
        case .agent:
            // No Duplicate Tab: a chat is copied with Fork Conversation…, which asks where the copy opens.
            kept.formUnion(["Agent Edits", "Files and Artifacts", "chat.sessionInfo", "chat.copy", "Checkpoints", "Continue in…",
                            "fork-conversation", "Archive", "agentChat.toggleNotificationMute", "Find in Chat…"])
            if !chatStore(tab, workspace).subagents.isEmpty { kept.insert(Self.subagentsItemID) }
        case .terminal:
            kept.formUnion([Self.restartShellTitle, "Connected Devices…", "Files and Links", "Paste", "Find…", "Clear", "Select Text…",
                            "Duplicate Tab"])
        case .browser:
            kept.formUnion(["Copy Link", Self.reloadTitle, "Hard Reload", "browser.find", "Open in Safari", "browser.mirrorFromMac",
                            "browser.openOnPhone", "Duplicate Tab"])
        case .simulator:
            kept.formUnion(["Home", "Lock", "Duplicate Tab"])
        }
        return kept
    }

    /// The drawer's bar under its header: the buttons the tab's whole list gives it by the
    /// drawer's rule, which are the ones it had before the drawer was cut (Aziz, 2026-12-06: "dont
    /// change the top horizontal bar"). An agent: Agent Edits, Session Info, Copy…; a terminal:
    /// Paste, Find…, Clear; a web page: Copy Link, Reload, Open in Safari.
    public func drawerBar(for kit: TabsKitTab) -> [TabsKitMenuItem]? {
        TabsKitMenuItem.drawerBar(of: pageMenu(for: kit))
    }
}
#endif
