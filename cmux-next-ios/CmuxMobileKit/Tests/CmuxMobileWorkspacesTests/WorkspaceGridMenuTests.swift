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
/// all-tabs options". The grid's More lists the workspace's own actions under Close All Tabs: the
/// ones its row has in Workspaces, each only where the row offers it, Close Workspace last. The
/// rows stand under the workspace's name with short titles (their full words wrapped to two lines
/// in the menu), and VoiceOver reads the full words.
@MainActor @Suite(.serialized) struct WorkspaceGridMenuTests {
    typealias Facts = WorkspaceGridMenu.Facts

    static func facts(title: String = "cmux", canManage: Bool = true, canArrange: Bool = true, canGroup: Bool = true, canDuplicate: Bool = true,
                      isPinned: Bool = false, isGrouped: Bool = false, groups: [Facts.Group] = []) -> Facts {
        Facts(title: title, canManage: canManage, canArrange: canArrange, canGroup: canGroup, canDuplicate: canDuplicate,
              isPinned: isPinned, isGrouped: isGrouped, groupChoices: groups)
    }

    static func titles(_ sections: [WorkspaceGridMenu.Section]) -> [[String]] { sections.map { $0.rows.map(\.title) } }
    static func titles(_ groups: [[WorkspaceGridMenu.Row]]) -> [[String]] { groups.map { $0.map(\.title) } }
    static func rows(_ menu: WorkspaceGridMenu) -> [WorkspaceGridMenu.Row] { menu.sections.flatMap(\.rows) }

    @Test func aManagedWorkspaceOffersItsActionsWithCloseLastAndAlone() {
        let menu = WorkspaceGridMenu(Self.facts())
        #expect(Self.titles(menu.sections) == [
            ["Rename…", "Pin", "Move to Group…", "Duplicate"],
            ["Close Workspace"],
        ])
        let rows = Self.rows(menu)
        #expect(rows.filter(\.isDestructive).map(\.title) == ["Close Workspace"])
        #expect(rows.map(\.action) == [.rename, .setPinned(true), nil, .duplicate, .close])
        #expect(rows.map(\.systemImage) == ["pencil", "pin", "folder.badge.questionmark", "plus.square.on.square", "xmark"])
    }

    /// The workspace's name heads its rows; Close Workspace has no header and keeps its full words.
    @Test func theWorkspacesNameHeadsItsRows() {
        let menu = WorkspaceGridMenu(Self.facts(title: "release prep"))
        #expect(menu.sections.map(\.title) == ["release prep", nil])
    }

    /// The short rows are read in full: the header is not read with each row.
    @Test func voiceOverReadsTheFullWords() {
        let groups = [Facts.Group(id: "g1", name: "Backend")]
        let rows = Self.rows(WorkspaceGridMenu(Self.facts(isGrouped: true, groups: groups)))
        #expect(rows.map { $0.spoken ?? $0.title } == ["Rename Workspace", "Pin Workspace", "Move Workspace to Group",
                                                        "Remove Workspace from Group", "Duplicate Workspace", "Close Workspace"])
        let pinned = Self.rows(WorkspaceGridMenu(Self.facts(isPinned: true)))[1]
        #expect(pinned.title == "Unpin" && pinned.spoken == "Unpin Workspace")
    }

    /// An offline Mac, or a workspace still being made: its row has no Rename or Close either.
    @Test func nothingIsOfferedForAWorkspaceThatCannotBeManaged() {
        #expect(WorkspaceGridMenu(Self.facts(canManage: false)).sections.isEmpty)
    }

    /// A Mac that takes Rename and Close but does not arrange: no pin and no group.
    @Test func pinAndGroupNeedAMacThatArranges() {
        let menu = WorkspaceGridMenu(Self.facts(canArrange: false, canGroup: false))
        #expect(Self.titles(menu.sections) == [["Rename…", "Duplicate"], ["Close Workspace"]])
    }

    /// Home is one workspace on the Mac: it has no Duplicate.
    @Test func homeHasNoDuplicate() {
        let menu = WorkspaceGridMenu(Self.facts(canDuplicate: false))
        #expect(!Self.rows(menu).contains { $0.id == "workspace.duplicate" })
        #expect(Self.titles(menu.sections)[0] == ["Rename…", "Pin", "Move to Group…"])
    }

    @Test func aPinnedWorkspaceOffersUnpin() {
        let pin = WorkspaceGridMenu(Self.facts(isPinned: true)).sections[0].rows[1]
        #expect(pin.title == "Unpin" && pin.systemImage == "pin.slash" && pin.action == .setPinned(false))
    }

    /// The row's Group folder: the Mac's other groups, then a new one by itself; Remove from Group
    /// only for a workspace that is in one.
    @Test func theGroupSubmenuListsTheMacsGroupsThenANewOne() {
        let groups = [Facts.Group(id: "g1", name: "Backend"), Facts.Group(id: "g2", name: "Design")]
        let menu = WorkspaceGridMenu(Self.facts(isGrouped: true, groups: groups))
        #expect(Self.titles(menu.sections)[0] == ["Rename…", "Pin", "Move to Group…", "Remove from Group", "Duplicate"])
        let move = menu.sections[0].rows[2]
        #expect(move.action == nil)
        #expect(Self.titles(move.children) == [["Backend", "Design"], ["Move Workspace to New Group"]])
        #expect(move.children.flatMap { $0 }.map(\.action) == [.moveToGroup("g1"), .moveToGroup("g2"), .moveToNewGroup])
        #expect(menu.sections[0].rows[3].action == .removeFromGroup)
    }

    /// A Mac with no group yet: the submenu still opens, on Move Workspace to New Group alone.
    @Test func withNoGroupsTheSubmenuOffersANewOne() {
        let move = WorkspaceGridMenu(Self.facts()).sections[0].rows[2]
        #expect(Self.titles(move.children) == [["Move Workspace to New Group"]])
        #expect(!Self.rows(WorkspaceGridMenu(Self.facts())).contains { $0.id == "workspace.group.remove" })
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

    /// The kit's hook: the workspace's sections, for the grid's More.
    @Test func theSourceGivesTheGridItsWorkspaceSections() throws {
        let rig = Self.rig()
        let menu = rig.source.overviewMenu()
        #expect(menu.count == 2)
        // The workspace's name heads its rows, as the grid's title reads.
        #expect(menu.first?.title == rig.store.workspace(id: "ws-cmux")?.title)
        #expect(menu.first?.items.first?.title == "Rename…")
        #expect(menu.first?.items.first?.accessibilityLabel == "Rename Workspace")
        #expect(menu.last?.title == nil)
        #expect(menu.last?.items.map(\.title) == ["Close Workspace"])
        #expect(menu.last?.items.first?.isDestructive == true)
        #expect(menu.flatMap(\.items).contains { $0.title == "Pin" || $0.title == "Unpin" })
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

    /// A Mac that went offline: the rows go, as its row's Rename and Close do in Workspaces.
    @Test func anOfflineMacOffersNothing() throws {
        let rig = Self.rig()
        let macID = try #require(rig.store.workspace(id: "ws-cmux")?.macID)
        for t in rig.store.teams.indices {
            for m in rig.store.teams[t].macs.indices where rig.store.teams[t].macs[m].id == macID {
                rig.store.teams[t].macs[m].isOnline = false
            }
        }
        #expect(rig.source.overviewMenu().isEmpty)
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
}
#endif
