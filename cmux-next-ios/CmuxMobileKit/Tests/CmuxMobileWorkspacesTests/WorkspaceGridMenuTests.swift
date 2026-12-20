import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileWorkspaces

// WorkspaceTabsSource is iOS-only, and `ws-cmux` is DEBUG mock data: these run in the iOS
// simulator test pass.
#if os(iOS) && DEBUG
import CmuxTabsKit

/// Aziz, 2026-12-15: "in the zoomed-out Safari tab layout, the top-right ellipsis menu should have
/// workspace-level actions (rename, pin, move to group, close workspace, etc.) in addition to the
/// all-tabs options"; 2026-12-17: "the top right ellipsis should have more things, all
/// intra-workspace level actions in particular". The grid's More has every action on the
/// workspace as a whole, in four sections: New Tab; Select Tabs; the workspace's own rows under
/// its name (the ones its row has in Workspaces, each only where the row offers it); Close All
/// Tabs and Close Workspace last. The workspace's rows are short (their full words wrapped to two
/// lines in the menu), and VoiceOver reads the full words.
@MainActor @Suite(.serialized) struct WorkspaceGridMenuTests {
    typealias Facts = WorkspaceGridMenu.Facts

    static let terminal = Facts.NewTab(id: "terminal", title: "Terminal", systemImage: "terminal")
    static let chat = Facts.NewTab(id: "agent", title: "Agent Chat", systemImage: "bubble")
    static let browser = Facts.NewTab(id: "browser", title: "Browser", systemImage: "globe")

    static func facts(title: String = "cmux", canManage: Bool = true, canArrange: Bool = true, canGroup: Bool = true, canDuplicate: Bool = true,
                      isPinned: Bool = false, isGrouped: Bool = false, groups: [Facts.Group] = [],
                      newTab: [Facts.NewTab] = [terminal, chat, browser], tabs: Int = 3, color: WorkspaceColor? = nil, hasColor: Bool? = nil,
                      hasUnread: Bool = false, hasLink: Bool = true) -> Facts {
        Facts(title: title, canManage: canManage, canArrange: canArrange, canGroup: canGroup, canDuplicate: canDuplicate,
              isPinned: isPinned, isGrouped: isGrouped, groupChoices: groups, newTabOptions: newTab, tabCount: tabs, color: color,
              hasColor: hasColor ?? (color != nil), hasUnread: hasUnread, hasLink: hasLink)
    }

    static func titles(_ sections: [WorkspaceGridMenu.Section]) -> [[String]] { sections.map { $0.rows.map(\.title) } }
    static func titles(_ groups: [[WorkspaceGridMenu.Row]]) -> [[String]] { groups.map { $0.map(\.title) } }
    static func rows(_ menu: WorkspaceGridMenu) -> [WorkspaceGridMenu.Row] { menu.sections.flatMap(\.rows) }
    static func row(_ menu: WorkspaceGridMenu, _ id: String) -> WorkspaceGridMenu.Row? { rows(menu).first { $0.id == id } }

    static let workspaceRows = ["Rename…", "Appearance", "Pin", "Mark as Unread", "Duplicate", "Move to Group…", "Copy Link"]

    /// Create, organize, the workspace, destructive: in that order, the destructive rows last.
    @Test func aManagedWorkspaceOffersEveryActionInFourSections() {
        let menu = WorkspaceGridMenu(Self.facts())
        #expect(Self.titles(menu.sections) == [["New"], ["Select Tabs"], Self.workspaceRows, ["Close All Tabs", "Close Workspace"]])
        let rows = Self.rows(menu)
        #expect(rows.filter(\.isDestructive).map(\.title) == ["Close All Tabs", "Close Workspace"])
        #expect(rows.map(\.action) == [nil, .selectTabs, .rename, nil, .setPinned(true), .setUnread(true), .duplicate, nil, .copyLink,
                                       .closeAllTabs, .close])
        #expect(rows.map(\.systemImage) == ["plus", "checkmark.circle", "pencil", "paintbrush", "pin", "envelope.badge", "plus.square.on.square",
                                            "folder.badge.questionmark", "link", "xmark.square", "xmark"])
    }

    /// New is the grid's (+): its options in its order, each its own row; one option is New Tab.
    @Test func newTabListsThePlusButtonsOptions() {
        let menu = WorkspaceGridMenu(Self.facts())
        let newTab = menu.sections[0].rows[0]
        #expect(newTab.action == nil)
        #expect(Self.titles(newTab.children) == [["Terminal", "Agent Chat", "Browser"]])
        #expect(newTab.children.flatMap { $0 }.map(\.action) == [.newTab("terminal"), .newTab("agent"), .newTab("browser")])
        #expect(newTab.children.flatMap { $0 }.map(\.systemImage) == ["terminal", "bubble", "globe"])
        let one = WorkspaceGridMenu(Self.facts(newTab: [Self.terminal])).sections[0].rows
        #expect(one.map(\.title) == ["New Tab"] && one.first?.action == .newTab("terminal") && one.first?.children.isEmpty == true)
        // No option (no link to the Mac): no row, as (+) says why instead.
        #expect(WorkspaceGridMenu(Self.facts(newTab: [])).sections.first?.rows.map(\.title) == ["Select Tabs"])
    }

    /// Select Tabs and Close All Tabs need a tab.
    @Test func selectAndCloseAllNeedATab() {
        let menu = WorkspaceGridMenu(Self.facts(tabs: 0))
        #expect(Self.row(menu, "workspace.selectTabs") == nil)
        #expect(Self.row(menu, "workspace.closeAllTabs") == nil)
        #expect(Self.titles(menu.sections).last == ["Close Workspace"])
    }

    /// The workspace's name heads its rows; the other sections have no header.
    @Test func theWorkspacesNameHeadsItsRows() {
        let menu = WorkspaceGridMenu(Self.facts(title: "release prep"))
        #expect(menu.sections.map(\.title) == [nil, nil, "release prep", nil])
    }

    /// The short rows are read in full: the header is not read with each row.
    @Test func voiceOverReadsTheFullWords() {
        let groups = [Facts.Group(id: "g1", name: "Backend")]
        let rows = WorkspaceGridMenu(Self.facts(isGrouped: true, groups: groups)).sections[2].rows
        #expect(rows.map { $0.spoken ?? $0.title } == ["Rename Workspace", "Appearance", "Pin Workspace", "Mark Workspace as Unread",
                                                        "Duplicate Workspace", "Move Workspace to Group", "Remove Workspace from Group",
                                                        "Copy Workspace Link"])
        let pinned = WorkspaceGridMenu(Self.facts(isPinned: true, hasUnread: true)).sections[2].rows
        #expect(pinned[2].title == "Unpin" && pinned[2].spoken == "Unpin Workspace")
        #expect(pinned[3].title == "Mark as Read" && pinned[3].spoken == "Mark Workspace as Read" && pinned[3].action == .setUnread(false))
    }

    /// An offline Mac, or a workspace still being made: its row has no workspace actions either;
    /// the grid's own rows stay (its Close All Tabs did before).
    @Test func aWorkspaceThatCannotBeManagedKeepsOnlyTheGridsRows() {
        let menu = WorkspaceGridMenu(Self.facts(canManage: false, newTab: []))
        #expect(Self.titles(menu.sections) == [["Select Tabs"], ["Close All Tabs"]])
    }

    /// A Mac that takes Rename and Close but does not arrange: no appearance, pin, read mark or group.
    @Test func arrangingRowsNeedAMacThatArranges() {
        let menu = WorkspaceGridMenu(Self.facts(canArrange: false, canGroup: false))
        #expect(Self.titles(menu.sections)[2] == ["Rename…", "Duplicate", "Copy Link"])
    }

    /// Home is one workspace on the Mac: it has no Duplicate. A workspace the Mac sent no link for
    /// has no Copy Link.
    @Test func homeHasNoDuplicateAndNoLinkNoCopy() {
        let menu = WorkspaceGridMenu(Self.facts(canDuplicate: false, hasLink: false))
        #expect(Self.titles(menu.sections)[2] == ["Rename…", "Appearance", "Pin", "Mark as Unread", "Move to Group…"])
    }

    @Test func aPinnedWorkspaceOffersUnpin() {
        let pin = WorkspaceGridMenu(Self.facts(isPinned: true)).sections[2].rows[2]
        #expect(pin.title == "Unpin" && pin.systemImage == "pin.slash" && pin.action == .setPinned(false))
    }

    /// Appearance is the Workspaces row's folder, one level deep: the palette (the current color
    /// checked, the others their swatch), Reset Color while it has a color, then Set Icon… (the
    /// picker has Remove Icon).
    @Test func appearanceOffersThePaletteAndTheIcon() throws {
        let colorNames = WorkspaceColor.allCases.map(\.title)
        let plain = try #require(Self.row(WorkspaceGridMenu(Self.facts()), "workspace.appearance"))
        #expect(Self.titles(plain.children) == [colorNames, ["Set Icon…"]])
        let colors = plain.children[0]
        #expect(colors.map(\.swatch) == WorkspaceColor.allCases.map { Optional($0) })
        #expect(colors.map(\.action) == WorkspaceColor.allCases.map { .setColor($0) })
        #expect(plain.children[1][0].action == .chooseIcon)

        let styled = try #require(Self.row(WorkspaceGridMenu(Self.facts(color: .blue)), "workspace.appearance"))
        #expect(Self.titles(styled.children) == [colorNames, ["Reset Color"], ["Set Icon…"]])
        let blue = try #require(styled.children[0].first { $0.title == "Blue" })
        #expect(blue.systemImage == "checkmark" && blue.swatch == nil)
        #expect(styled.children[1][0].action == .setColor(nil))
        // A color of the Mac's own (not one of the palette): nothing checked, Reset Color offered.
        let own = try #require(Self.row(WorkspaceGridMenu(Self.facts(hasColor: true)), "workspace.appearance"))
        #expect(Self.titles(own.children) == [colorNames, ["Reset Color"], ["Set Icon…"]])
        #expect(!own.children[0].contains { $0.systemImage == "checkmark" })
    }

    /// Move to Group…: the Mac's other groups, then a new one by itself; Remove from Group only for
    /// a workspace that is in one.
    @Test func theGroupSubmenuListsTheMacsGroupsThenANewOne() throws {
        let groups = [Facts.Group(id: "g1", name: "Backend"), Facts.Group(id: "g2", name: "Design")]
        let menu = WorkspaceGridMenu(Self.facts(isGrouped: true, groups: groups))
        #expect(Self.titles(menu.sections)[2] == ["Rename…", "Appearance", "Pin", "Mark as Unread", "Duplicate", "Move to Group…",
                                                  "Remove from Group", "Copy Link"])
        let move = try #require(Self.row(menu, "workspace.group"))
        #expect(move.action == nil)
        #expect(Self.titles(move.children) == [["Backend", "Design"], ["Move Workspace to New Group"]])
        #expect(move.children.flatMap { $0 }.map(\.action) == [.moveToGroup("g1"), .moveToGroup("g2"), .moveToNewGroup])
        #expect(Self.row(menu, "workspace.group.remove")?.action == .removeFromGroup)
    }

    /// A Mac with no group yet: the submenu still opens, on Move Workspace to New Group alone.
    @Test func withNoGroupsTheSubmenuOffersANewOne() throws {
        let move = try #require(Self.row(WorkspaceGridMenu(Self.facts()), "workspace.group"))
        #expect(Self.titles(move.children) == [["Move Workspace to New Group"]])
        #expect(Self.row(WorkspaceGridMenu(Self.facts()), "workspace.group.remove") == nil)
    }

    /// The Workspaces row's long-press menu builds its Move to Group… and Remove from Group from
    /// `groupRows`, the grid's own rows (Aziz, 2026-12-19: "also workspace rows should have the
    /// option to move to a workspace group via context menu"): the same rows, words, symbols and
    /// actions, in a group or not.
    @Test func theRowMenuAndTheGridShareTheGroupRows() {
        let groups = [Facts.Group(id: "g1", name: "Backend"), Facts.Group(id: "g2", name: "Design")]
        for grouped in [false, true] {
            let grid = Self.rows(WorkspaceGridMenu(Self.facts(isGrouped: grouped, groups: groups))).filter { $0.id.hasPrefix("workspace.group") }
            let shared = WorkspaceGridMenu.groupRows(choices: groups, isGrouped: grouped)
            #expect(shared == grid)
            #expect(shared.map(\.title) == (grouped ? ["Move to Group…", "Remove from Group"] : ["Move to Group…"]))
            #expect(shared.map(\.spoken) == (grouped ? ["Move Workspace to Group", "Remove Workspace from Group"] : ["Move Workspace to Group"]))
        }
        // A Mac group by the name it shows ("Unnamed Group" for one without a name).
        let unnamed = MacWorkspaceGroup(id: "g3", name: "", color: nil, index: 0)
        #expect(Facts.Group(unnamed) == Facts.Group(id: "g3", name: "Unnamed Group"))
    }

    // MARK: The source

    struct Rig {
        let store: AppStore
        let backend: MockWorkspaceCreationBackend
        let source: WorkspaceTabsSource
        let exits: Box
    }

    final class Box { var count = 0 }

    static func rig() -> Rig {
        let store = AppStore.mock(tabMemory: .inMemory())
        let backend = MockWorkspaceCreationBackend(latency: .zero)
        let source = WorkspaceTabsSource(store: store, workspaceID: "ws-cmux", creator: WorkspaceCreator(store: store, backend: backend))
        source.drafts = nil
        source.dismissKeyboard = {}
        let exits = Box()
        source.exit = { exits.count += 1 }
        source.opened()
        source.refreshTabs()
        return Rig(store: store, backend: backend, source: source, exits: exits)
    }

    static func item(_ rig: Rig, _ title: String) -> TabsKitMenuItem? {
        rig.source.overviewMenu().flatMap(\.items).first { $0.title == title }
    }

    /// The kit's hook: the whole of the grid's More, in its four sections.
    @Test func theSourceGivesTheGridTheWholeMenu() throws {
        let rig = Self.rig()
        let menu = rig.source.overviewMenu()
        #expect(menu.map(\.title) == [nil, nil, rig.store.workspace(id: "ws-cmux")?.title, nil])
        // New's rows are the grid's (+) options, in its order (one option: New Tab).
        let options = rig.source.newTabOptions
        #expect(!options.isEmpty)
        if options.count == 1 {
            #expect(menu[0].items.map(\.title) == ["New Tab"])
        } else {
            #expect(menu[0].items.map(\.title) == ["New"])
            #expect(menu[0].items[0].children.flatMap { $0 }.map(\.title) == options.map(\.title))
        }
        #expect(menu[1].items.map(\.title) == ["Select Tabs"])
        #expect(menu[2].items.first?.title == "Rename…")
        #expect(menu[2].items.first?.accessibilityLabel == "Rename Workspace")
        #expect(menu[3].items.map(\.title) == ["Close All Tabs", "Close Workspace"])
        #expect(menu[3].items.map(\.isDestructive) == [true, true])
        #expect(menu.flatMap(\.items).contains { $0.title == "Pin" || $0.title == "Unpin" })
    }

    /// New Tab, Select Tabs and Close All Tabs ask the kit for its own step (`TabsView`'s
    /// overviewRequest), the same as the grid's (+), a card's Select Tabs and the kit's More did.
    @Test func theGridsOwnRowsAskTheKit() throws {
        let rig = Self.rig()
        let newTab = try #require(rig.source.overviewMenu().first?.items.first)
        let first = newTab.children.first?.first ?? newTab
        let option = try #require(rig.source.newTabOptions.first)
        first.action()
        #expect(rig.source.overviewRequest == .newTab(option))
        rig.source.overviewRequest = nil
        try #require(Self.item(rig, "Select Tabs")).action()
        #expect(rig.source.overviewRequest == .selectTabs)
        rig.source.overviewRequest = nil
        try #require(Self.item(rig, "Close All Tabs")).action()
        #expect(rig.source.overviewRequest == .closeAll)
        // None of them is a workspace question.
        #expect(rig.source.renamingWorkspace == nil && rig.source.closingWorkspace == nil)
    }

    /// Appearance's palette colors the workspace, Reset Color clears it; Set Icon… opens the
    /// row's picker over the screen.
    @Test func appearanceColorsAndIconsTheWorkspace() throws {
        let rig = Self.rig()
        func appearance() -> [TabsKitMenuItem] { (Self.item(rig, "Appearance")?.children ?? []).flatMap { $0 } }
        let purple = try #require(appearance().first { $0.title == "Purple" })
        #expect(purple.image != nil)
        purple.action()
        #expect(WorkspaceColor(stored: rig.store.workspace(id: "ws-cmux")?.colorHex) == .purple)
        try #require(appearance().first { $0.title == "Reset Color" }).action()
        #expect(rig.store.workspace(id: "ws-cmux")?.colorHex == nil)
        #expect(!appearance().contains { $0.title == "Reset Color" })

        try #require(appearance().first { $0.title == "Set Icon…" }).action()
        #expect(rig.source.choosingWorkspaceIcon?.id == "ws-cmux")
        #expect(rig.source.sheetCoversPage)
    }

    /// Mark as Read / Unread flips the workspace's unread mark, and the row follows.
    @Test func theReadMarkFlips() throws {
        let rig = Self.rig()
        let unread = try #require(rig.store.workspace(id: "ws-cmux")?.hasUnread)
        let row = try #require(Self.item(rig, unread ? "Mark as Read" : "Mark as Unread"))
        row.action()
        #expect(rig.store.workspace(id: "ws-cmux")?.hasUnread == !unread)
        #expect(Self.item(rig, unread ? "Mark as Unread" : "Mark as Read") != nil)
    }

    /// Aziz, 2026-12-19: "I only see Mark Workspace as Read in the options of a workspace row when I
    /// should be seeing Mark Workspace as Unread." A workspace opened on this phone since its last
    /// activity shows read (no Done) while its Mac still counts it unread: the toggle follows the
    /// row, so it offers Mark as Unread, and that shows it unread again.
    @Test func theReadMarkFollowsWhatTheRowShows() throws {
        let rig = Self.rig()
        rig.store.updateWorkspace("ws-cmux") { $0.needsAttention = false; $0.hasUnread = true }
        let ws = try #require(rig.store.workspace(id: "ws-cmux"))
        func status() throws -> WorkspaceStatus {
            WorkspaceStatus(try #require(rig.store.workspace(id: "ws-cmux")), isOnline: true, seenAt: rig.store.seenAt["ws-cmux"])
        }
        // Opened here after its last activity: the row shows it read, the Mac's flag is still set.
        rig.store.markSeen("ws-cmux", at: ws.lastActivityAt.addingTimeInterval(1))
        #expect(try status() == .idle)
        #expect(rig.store.workspace(id: "ws-cmux")?.hasUnread == true)
        #expect(Self.item(rig, "Mark as Read") == nil, "a row that shows read never offers Mark as Read")
        let mark = try #require(Self.item(rig, "Mark as Unread"))
        mark.action()
        #expect(try status() == .done, "Mark as Unread shows the row unread")
        #expect(Self.item(rig, "Mark as Read") != nil)
    }

    /// Copy Link puts the workspace's link on the pasteboard, as the row's Copy Workspace Link.
    @Test func copyLinkCopiesTheWorkspacesLink() throws {
        let rig = Self.rig()
        guard let link = rig.store.workspace(id: "ws-cmux")?.copyLinkText else {
            #expect(Self.item(rig, "Copy Link") == nil)
            return
        }
        var copied: [String] = []
        rig.source.copyText = { copied.append($0) }
        try #require(Self.item(rig, "Copy Link")).action()
        #expect(copied == [link])
    }

    @Test func pinTogglesTheWorkspacesPinAndTheRowFollows() throws {
        let rig = Self.rig()
        let pinned = try #require(rig.store.workspace(id: "ws-cmux")?.isPinned)
        let title = pinned ? "Unpin" : "Pin"
        let pin = try #require(Self.item(rig, title))
        #expect(pin.accessibilityLabel == (pinned ? "Unpin Workspace" : "Pin Workspace"))
        pin.action()
        #expect(rig.store.workspace(id: "ws-cmux")?.isPinned == !pinned)
        #expect(Self.item(rig, pinned ? "Pin" : "Unpin") != nil)
    }

    /// Rename… asks over the screen (the grid stays), and the answer renames at once.
    @Test func renameAsksThenRenames() throws {
        let rig = Self.rig()
        let rename = try #require(Self.item(rig, "Rename…"))
        rename.action()
        let asked = try #require(rig.source.renamingWorkspace)
        #expect(asked.id == "ws-cmux")
        #expect(rig.exits.count == 0)
        rig.source.renameWorkspace(asked, to: "release prep")
        #expect(rig.store.workspace(id: "ws-cmux")?.title == "release prep")
    }

    /// The Mac's groups are the submenu's rows, and choosing one moves the workspace there.
    @Test func aGroupRowMovesTheWorkspaceIntoIt() throws {
        let rig = Self.rig()
        let macID = try #require(rig.store.workspace(id: "ws-cmux")?.macID)
        rig.backend.listedGroups[macID] = [MacWorkspaceGroup(id: "g-backend", name: "Backend")]
        let move = try #require(Self.item(rig, "Move to Group…"))
        #expect(move.children.map { $0.map(\.title) } == [["Backend"], ["Move Workspace to New Group"]])
        let backend = try #require(move.children.first?.first)
        backend.action()
        #expect(rig.store.workspace(id: "ws-cmux")?.group?.id == "g-backend")
        #expect(Self.item(rig, "Remove from Group")?.accessibilityLabel == "Remove Workspace from Group")
        // Move Workspace to New Group asks for its name first.
        let new = try #require(move.children.last?.first)
        new.action()
        #expect(rig.source.groupingWorkspace?.id == "ws-cmux")
    }

    /// Close Workspace asks first; confirmed, the screen goes back to Workspaces once, the row goes
    /// from the list, and nothing says the workspace "was closed on" the Mac: the person closed it.
    @Test func closeAsksThenLeavesForWorkspacesWithNoNotice() throws {
        let rig = Self.rig()
        let close = try #require(Self.item(rig, "Close Workspace"))
        close.action()
        let asked = try #require(rig.source.closingWorkspace)
        #expect(rig.exits.count == 0)
        #expect(rig.store.workspace(id: "ws-cmux") != nil)
        rig.source.closeWorkspace(asked)
        #expect(rig.exits.count == 1)
        #expect(rig.store.workspace(id: "ws-cmux") == nil)
        // The Mac's own word of the close, after: no second exit and no notice.
        rig.store.noteClosed(macID: asked.macID, tabs: [:], workspaces: ["ws-cmux"])
        rig.source.refreshTabs()
        #expect(rig.exits.count == 1)
        #expect(rig.store.closeNotice == nil && rig.source.closeNotice == nil)
    }

    /// A Mac that went offline: the workspace's rows go, as its row's Rename and Close do in
    /// Workspaces; Close All Tabs stays, as the kit's own row did.
    @Test func anOfflineMacOffersOnlyTheGridsRows() throws {
        let rig = Self.rig()
        let macID = try #require(rig.store.workspace(id: "ws-cmux")?.macID)
        for t in rig.store.teams.indices {
            for m in rig.store.teams[t].macs.indices where rig.store.teams[t].macs[m].id == macID {
                rig.store.teams[t].macs[m].isOnline = false
            }
        }
        let titles = rig.source.overviewMenu().flatMap(\.items).map(\.title)
        #expect(!titles.contains("Rename…") && !titles.contains("Close Workspace"))
        #expect(titles.last == "Close All Tabs")
    }

    /// One copy of the words: the row's menu in Workspaces shows them, and the grid's rows read them.
    @Test func theWordsAreTheWorkspacesRowsOwn() {
        #expect(WorkspaceActionCopy.pinTitle(pinned: false) == "Pin Workspace")
        #expect(WorkspaceActionCopy.pinTitle(pinned: true) == "Unpin Workspace")
        #expect(WorkspaceActionCopy.closeTitle == "Close Workspace")
        #expect(WorkspaceActionCopy.closeQuestion("cmux") == "Close \u{201C}cmux\u{201D}?")
        #expect(WorkspaceActionCopy.closeMessage(macName: "Mac Studio") == "Its tabs close on Mac Studio.")
        #expect(WorkspaceActionCopy.closeMessage(macName: nil) == "Its tabs close on the Mac.")
        #expect(WorkspaceActionCopy.renameQuestion == "Rename Workspace")
    }

    /// Aziz, 2026-12-18: the phone archives like the Mac. Archive comes after Duplicate only where
    /// its Mac keeps the sidebar document, and reads Unarchive on an archived workspace.
    @Test func archiveFollowsTheMacsDocumentAndTheMark() {
        #expect(Self.row(WorkspaceGridMenu(Self.facts()), "workspace.archive") == nil)
        var facts = Self.facts()
        facts.canArchive = true
        let menu = WorkspaceGridMenu(facts)
        #expect(menu.sections[2].rows.map(\.title) == ["Rename…", "Appearance", "Pin", "Mark as Unread", "Duplicate", "Archive", "Move to Group…", "Copy Link"])
        let archive = Self.row(menu, "workspace.archive")
        #expect(archive?.action == .setArchived(true))
        #expect(archive?.spoken == "Archive Workspace")
        #expect(archive?.systemImage == "archivebox")
        facts.isArchived = true
        let back = Self.row(WorkspaceGridMenu(facts), "workspace.archive")
        #expect(back?.title == "Unarchive")
        #expect(back?.spoken == "Unarchive Workspace")
        #expect(back?.action == .setArchived(false))
        #expect(back?.systemImage == "tray.and.arrow.up")
    }
}
#endif
