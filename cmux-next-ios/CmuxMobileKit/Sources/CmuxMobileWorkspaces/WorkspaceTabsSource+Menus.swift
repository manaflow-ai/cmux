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
            if groups.isEmpty { return show("No saved tab groups on \(macName). Pin Group saves one.", symbol: ToastSymbol.info) }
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
            show("Reopened \(saved.displayName).", symbol: ToastSymbol.done)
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
            show("Deleted \(saved.displayName).", symbol: ToastSymbol.done)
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
            TabsKitMenuItem(title: SavedTabGroupAction.reopen.title, systemImage: "bookmark.fill") { [weak self] in
                Task { await self?.openSavedGroups(.reopen, from: tab.id) }
            },
            TabsKitMenuItem(title: SavedTabGroupAction.delete.title, systemImage: "trash") { [weak self] in
                Task { await self?.openSavedGroups(.delete, from: tab.id) }
            },
        ]
    }

    /// A refusal: the phone's or the Mac's own sentence when it is written for the person,
    /// else one short line ("Couldn't fork Claude.").
    func show(_ error: any Error, doing verb: String, _ title: String) {
        if let error = error as? WorkspaceCreationError, error.isForPerson {
            show(named(error.message))
        } else {
            show(TabNotice(action: .other(verb: verb, title: title), macName: macName, reason: Self.message(error)))
        }
        CmuxMobileTheme.standard.haptics.error()
    }

    /// The Mac's New Tab rows on a tab: New Tab to the Right and of the Same Kind (its tab
    /// menu), at Start and at End (its palette). On a phone tab, a new phone tab on the Mac's
    /// booted simulator.
    func newTabItems(_ tab: WorkspaceTab) -> [TabsKitMenuItem] {
        guard canEditTabs else { return [] }
        // A phone tab's new tab is another phone tab: only on a Mac that streams simulators.
        if tab.kind == .simulator {
            guard let workspace, let creator,
                  creator.backend.tabKinds(on: workspace.macID).contains(where: { $0.family == NewTabKind.simulator.family }) else { return [] }
        }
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
            ? [TabsKitMenuItem(title: "Clear Tab Name", systemImage: "pencil.slash") { [weak self] in Task { await self?.clearName(tab.id) } }]
            : []
        return [
            TabsKitMenuItem(title: "Rename Tab…", systemImage: "pencil") { [weak self] in self?.startRename(tab.id) },
        ] + clear + [
            TabsKitMenuItem(title: tab.isPinned ? "Unpin Tab" : "Pin Tab", systemImage: tab.isPinned ? "pin.slash" : "pin") { [weak self] in
                Task { await self?.setPinned(tab.id, !tab.isPinned) }
            },
            TabsKitMenuItem(title: "Duplicate Tab", systemImage: "plus.square.on.square") { [weak self] in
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
            items.append(TabsKitMenuItem(title: TabGroupEdit.remove.title, systemImage: "rectangle.badge.minus") { [weak self] in
                Task { await self?.editGroup(.remove, tab.id) }
            })
            items.append(TabsKitMenuItem(id: "tab-group-actions", title: "Tab Group: \(group.displayName)…", systemImage: "folder") { [weak self] in
                self?.route = .tabGroup(group.id)
            })
        } else if !tab.isPinned {
            items.append(TabsKitMenuItem(title: TabGroupEdit.create.title, systemImage: "rectangle.badge.plus") { [weak self] in
                Task { await self?.editGroup(.create, tab.id) }
            })
            if !groups(besides: tab).isEmpty {
                items.append(TabsKitMenuItem(title: TabGroupEdit.add(group: "").title, systemImage: "rectangle.stack.badge.plus") { [weak self] in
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
            items.append(TabsKitMenuItem(title: "Move Tab to Workspace…", systemImage: "arrow.right.square") { [weak self] in
                self?.movingTab = tab
            })
        }
        if workspace?.isHome == true { return items }
        items.append(TabsKitMenuItem(title: "Move Tab to New Workspace", systemImage: "rectangle.portrait.and.arrow.right") { [weak self] in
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
        return TabsKitMenuItem(id: "chat.toggleQueueing", title: queueing ? "Turn Off Prompt Queueing" : "Turn On Prompt Queueing",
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

    public func pageMenu(for kit: TabsKitTab) -> [[TabsKitMenuItem]] {
        if kit.id == Self.screenSharingTabID { return screenSharingPageMenu }
        guard let workspace, let tab = workspaceTab(kit.id) else { return [] }
        let edit = editItems(tab) + newTabItems(tab) + groupItems(tab) + moveItems(tab) + savedGroupItems(tab)
        // Mention in Chief… (the Mac's tab and chat row action): Chief opens with a link to this
        // tab in its message box; the Copy rows.
        // Command Palette…: every row of these menus, searchable (Cmd-Shift-P, Cmd-K).
        // No Panes or Screens rows: hidden until those pages are redesigned (Aziz, 2026-12-06).
        let layoutPages = paletteItems + messageItems(tab, in: workspace) + copyItems(tab, in: workspace)
        let close = TabsKitMenuItem(title: "Close Tab", systemImage: "xmark", isDestructive: true) { [weak self] in Task { _ = await self?.close(kit.id) } }
        let closes = [close] + sideCloseItems(tab)
        let leave = TabsKitMenuItem(title: "All Workspaces", systemImage: "square.stack.3d.up") { [weak self] in self?.leaveForList(.show) }
        // The Mac's Reveal Workspace in Sidebar: back to the list, this workspace's row shown and flashed.
        let reveal = TabsKitMenuItem(id: "workspace.reveal", title: "Reveal in Workspaces List", systemImage: "scope") { [weak self] in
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
                    TabsKitMenuItem(title: "Agent Edits", systemImage: "plus.forwardslash.minus",
                                    isEnabled: AgentChatSurface.hasAgentEdits(store)) { surface.openAllChanges(of: store) },
                    TabsKitMenuItem(title: "Files and Artifacts", systemImage: "folder") { surface.showArtifacts = true },
                    TabsKitMenuItem(id: "chat.sessionInfo", title: "Session Info", systemImage: "info.circle") { surface.parityRoute = .sessionInfo },
                    // The Mac's Copy rows (Agent Name, Session ID, Harness Session ID, Conversation as
                    // Markdown, Session Details, Working Directory, Chat Host), one sheet for the menu.
                    TabsKitMenuItem(id: "chat.copy", title: "Copy…", systemImage: "doc.on.doc") { surface.showCopyChoices = true },
                ],
                [
                    TabsKitMenuItem(title: store.subagents.isEmpty ? "Subagents" : "Subagents (\(store.subagents.count))",
                                    systemImage: "person.2.wave.2") { surface.parityRoute = .subagents },
                ] + (store.source.supportsCheckpoints
                    ? [TabsKitMenuItem(title: "Checkpoints", systemImage: "clock.arrow.circlepath") { surface.parityRoute = .checkpoints }]
                    : []) + [
                    TabsKitMenuItem(title: "Continue in…", systemImage: "arrow.triangle.branch") { surface.parityRoute = .handoff },
                ] + chatItems(tab) + muteItems(tab),
                [
                    TabsKitMenuItem(title: "Find in Chat…", systemImage: "magnifyingglass", isEnabled: !store.turns.isEmpty) {
                        surface.openFind()
                    },
                    TabsKitMenuItem(id: "chat.jumpToTurn", title: "Jump to Turn…", systemImage: "arrow.up.arrow.down", isEnabled: !store.turns.isEmpty) {
                        surface.openTurnNavigator()
                    },
                    TabsKitMenuItem(id: "chat.textAndWidth", title: "Text and Width…", systemImage: "textformat.size") {
                        surface.showDisplaySettings = true
                    },
                    Self.queueingItem(),
                ] + (canEditTabs && chatsBackend != nil
                    ? [TabsKitMenuItem(title: "Open Chat Folder in Terminal", systemImage: "apple.terminal") { [weak self] in
                        Task { await self?.openChatFolderInTerminal(tab.id) }
                    }] : []) + chatsItems,
                layoutPages,
                edit,
                [leave, reveal],
                [
                    TabsKitMenuItem(title: "Stop Agent", systemImage: "stop.circle", isEnabled: store.isRunning, isDestructive: true) { store.cancel() },
                ] + closes,
            ].filter { !$0.isEmpty }
        case .terminal:
            let own = terminal.actions(for: tab, in: workspace).map { action in
                TabsKitMenuItem(title: action.title, systemImage: action.systemImage, isEnabled: action.isEnabled,
                                isDestructive: action.isDestructive) { action.perform() }
            }
            let copy = TabsKitMenuItem(title: "Copy Directory", systemImage: "doc.on.doc") { UIPasteboard.general.string = tab.subtitle ?? workspace.directory }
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
                ? !canMirror(tab) ? [] : [TabsKitMenuItem(id: "browser.mirrorFromMac", title: "Mirror from \(macName)", systemImage: "macbook") { [weak self] in
                    self?.mirrorFromMac(tab.id)
                }]
                : canOpenOnPhone(tab)
                ? [TabsKitMenuItem(id: "browser.openOnPhone", title: "Open on iPhone", systemImage: "iphone") { [weak self] in
                    self?.openOnPhone(tab.id)
                }]
                : []
            return [
                [
                    TabsKitMenuItem(title: "Copy Link", systemImage: "link", isEnabled: model.url != nil) { UIPasteboard.general.url = model.url },
                    TabsKitMenuItem(title: "Reload", systemImage: "arrow.clockwise") { model.reloadOrStop() },
                ] + (streamedPage.map { page in
                    [
                        TabsKitMenuItem(title: "Hard Reload", systemImage: "arrow.clockwise.circle") { page.hardReload() },
                        // The Mac's Find… (Cmd-F): the find bar over the page; the Mac's browser finds.
                        TabsKitMenuItem(id: "browser.find", title: "Find…", systemImage: "magnifyingglass") { page.showFind() },
                    ]
                } ?? []) + [
                    TabsKitMenuItem(title: "Open in Safari", systemImage: "safari", isEnabled: web != nil) {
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
                    TabsKitMenuItem(title: "Home", systemImage: "circle", isEnabled: model != nil) { model?.pressButton("home") },
                    TabsKitMenuItem(title: "Lock", systemImage: "lock", isEnabled: model != nil) { model?.pressButton("lock") },
                ],
                layoutPages,
                edit,
                [leave, reveal],
                closes,
            ].filter { !$0.isEmpty }
        }
    }
}
#endif
