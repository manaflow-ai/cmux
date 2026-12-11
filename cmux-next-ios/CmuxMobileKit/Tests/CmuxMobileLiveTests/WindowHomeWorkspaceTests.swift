import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// A window's own Home (the Mac's `WorkspaceModel.isWindowHome`, cmux#27880): a workspace the Mac
/// makes, titled "Chief", whose pane holds Home's page tab (`conversation.page` "home-dock") first.
/// The Mac's sidebar lists it under its Home item, never as a workspace row (`SidebarMapping`
/// filters `isAnyHome`). The phone reaches it from its own Chief tab, so it is never a Workspaces
/// row, pinned or not, as the store's home workspace (`kind` "home") never is.
@Suite struct WindowHomeWorkspaceTests {
    static func homePage(_ surface: Int) -> String {
        #"{"surface":\#(surface),"kind":"conversation","title":"Chief","conversation":{"page":"home-dock"}}"#
    }

    static func row(_ id: Int, key: String, name: String, resource: String, pinned: Bool = false, tabs: [String]) -> String {
        #"{"id":\#(id),"key":"\#(key)","name":"\#(name)","resource_id":"\#(resource)","kind":"normal","pinned":\#(pinned),"screens":[{"id":\#(id),"active":true,"active_pane":\#(id),"panes":[{"id":\#(id),"active_tab":0,"tabs":[\#(tabs.joined(separator: ","))]}]}]}"#
    }

    static func pty(_ surface: Int) -> String { #"{"surface":\#(surface),"kind":"pty","title":"zsh","cwd":"/Users/me"}"# }

    /// The Mac's rows: two pinned workspaces with a pinned window Home between them, a user
    /// workspace named "Chief", one whose Home page is not its pane's first tab, and an unpinned
    /// window Home.
    static func reply(chiefPinned: Bool = true) -> Data {
        Data(("""
        {"ok":true,"data":{"registry_id":"reg","workspace_revision":3,"workspaces":[
        """ + [
            row(1, key: "a", name: "stress-0605", resource: "ws_a", pinned: true, tabs: [pty(11)]),
            row(2, key: "chief", name: "Chief", resource: "ws_chief", pinned: chiefPinned, tabs: [homePage(21), pty(22)]),
            row(3, key: "b", name: "Performance", resource: "ws_b", pinned: true, tabs: [pty(31)]),
            row(4, key: "named", name: "Chief", resource: "ws_named", tabs: [pty(41)]),
            row(5, key: "later", name: "later", resource: "ws_later", tabs: [pty(51), homePage(52)]),
            row(6, key: "chief2", name: "Chief", resource: "ws_chief2", tabs: [homePage(61)]),
        ].joined(separator: ",") + "]}}").utf8)
    }

    @Test(arguments: [true, false])
    func aWindowHomeIsNotAWorkspaceRow(chiefPinned: Bool) throws {
        let tree = try DaemonTree(reply: Self.reply(chiefPinned: chiefPinned), macID: "mac")
        #expect(tree.workspaces.map(\.id) == ["a", "b", "named", "later"])
        #expect(tree.homeWorkspaces.map(\.id) == ["chief", "chief2"])
        #expect(tree.homeWorkspaces.allSatisfy { $0.isHome })
        // Pinned keeps the Mac's other pins, in order, with nothing in Chief's place.
        #expect(tree.workspaces.filter(\.isPinned).map(\.id) == ["a", "b"])
        // Its tabs stay known (Feed, notifications), as the home workspace's do.
        #expect(tree.surfaces["s21"] == 21)
    }

    /// The Mac's sidebar document pins the window Home's tile between two others: the phone's
    /// Pinned section is the other two, in the Mac's order, and Pin moves address tiles by id,
    /// so the hidden tile shifts no index.
    @Test func aPinnedWindowHomeTileLeavesThePinnedSectionAndItsNeighboursInPlace() throws {
        var tree = try DaemonTree(reply: Self.reply(), macID: "mac")
        let pins = [SidebarArrangement.Pin(itemID: "itm_a", value: "reg:ws_a"), .init(itemID: "itm_chief", value: "reg:ws_chief"),
                    .init(itemID: "itm_b", value: "reg:ws_b")]
        let arrangement = SidebarArrangement(pins: pins, documentItems: ["reg:ws_a": "itm_a", "reg:ws_chief": "itm_chief", "reg:ws_b": "itm_b"])
        tree.apply(arrangement)
        #expect(tree.workspaces.map(\.id).contains("chief") == false)
        let pinned = tree.workspaces.filter(\.isPinned).sorted { ($0.pinIndex ?? 0) < ($1.pinIndex ?? 0) }
        #expect(pinned.map(\.id) == ["a", "b"])
        let move = try #require(LiveWorkspaceCreationBackend.pinMove(pinned[1], next: pinned[0], after: false, in: arrangement, registryID: "reg"))
        #expect(move.params["items"] as? [String] == ["itm_b"])
        #expect(move.params["to"] as? [String: String] == ["section": "sec_pinned", "before": "itm_a"])
    }

    @Test func theListMatchesAfterAReset() async throws {
        let projection = WorkspaceProjection()
        let tree = try await projection.reset(snapshot: Self.reply(), macID: "mac")
        #expect(tree.workspaces.map(\.id) == ["a", "b", "named", "later"])
        #expect(tree.homeWorkspaces.map(\.id) == ["chief", "chief2"])
    }

    /// The Mac makes a window Home as a workspace first and adds its Home page after: the row
    /// leaves the list when the page arrives, and a later reorder (another workspace added)
    /// does not bring it back.
    @Test func aWindowHomeLeavesTheListWhenItsPagePutsItThere() async throws {
        let projection = WorkspaceProjection()
        _ = try await projection.reset(snapshot: Self.reply(), macID: "mac")
        func event(_ kind: DaemonTreeDelta.Kind, workspace: Int, screen: Int? = nil, pane: Int? = nil, surface: Int? = nil,
                   index: Int? = nil, entity: String?, revision: Int? = nil) -> DaemonEvent {
            .delta(DaemonTreeDelta(kind: kind, workspace: workspace, screen: screen, pane: pane, surface: surface, index: index,
                                   entity: entity.map { Data($0.utf8) }, workspaceRevision: revision, registryID: "reg"))
        }
        let empty = #"{"id":7,"key":"chief3","name":"Chief","resource_id":"ws_chief3","screens":[{"id":7,"active":true,"panes":[{"id":7,"tabs":[]}]}]}"#
        let added = try await projection.apply(event(.workspaceAdded, workspace: 7, index: 0, entity: empty, revision: 4),
                                               agents: AgentStates(), activity: [:])
        #expect(added?.tree.workspaces.map(\.id).first == "chief3")
        let page = try await projection.apply(event(.tabAdded, workspace: 7, screen: 7, pane: 7, surface: 71, index: 0, entity: Self.homePage(71)),
                                              agents: AgentStates(), activity: [:])
        #expect(page?.tree.workspaces.map(\.id) == ["a", "b", "named", "later"])
        #expect(page?.tree.homeWorkspaces.map(\.id).contains("chief3") == true)
        let other = Self.row(8, key: "new", name: "new", resource: "ws_new", tabs: [Self.pty(81)])
        let more = try await projection.apply(event(.workspaceAdded, workspace: 8, index: 0, entity: other, revision: 5),
                                              agents: AgentStates(), activity: [:])
        #expect(more?.tree.workspaces.map(\.id) == ["new", "a", "b", "named", "later"])
        // Its Home page closed, it is a workspace again, as the Mac's sidebar then lists it.
        let closed = try await projection.apply(event(.tabClosed, workspace: 7, screen: 7, pane: 7, surface: 71, entity: nil),
                                                agents: AgentStates(), activity: [:])
        #expect(closed?.tree.workspaces.map(\.id).contains("chief3") == true)
    }
}
