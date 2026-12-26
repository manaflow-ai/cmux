import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// A Mac window's Dock panel (Toggle Right Dock) is a daemon workspace of kind `dock`
/// (`workspace-kind-dock-v1`). The Mac's sidebar never lists it, so the phone's Workspaces list
/// never does either: the phone showed the Mac's right Dock as a workspace named "Dock", holding
/// the Dock's chat tab. Its tabs stay known (Feed, notifications), as a Home's do.
@Suite struct DockPanelWorkspaceTests {
    static func row(_ id: Int, key: String, name: String, kind: String, tab: String) -> String {
        #"{"id":\#(id),"key":"\#(key)","name":"\#(name)","resource_id":"ws_\#(key)","kind":"\#(kind)","pinned":false,"screens":[{"id":\#(id),"active":true,"active_pane":\#(id),"panes":[{"id":\#(id),"active_tab":0,"tabs":[\#(tab)]}]}]}"#
    }

    static func pty(_ surface: Int) -> String { #"{"surface":\#(surface),"kind":"pty","title":"zsh","cwd":"/Users/me"}"# }

    static func chat(_ surface: Int) -> String {
        #"{"surface":\#(surface),"kind":"conversation","title":"Chief","conversation":{"conversation":"conv_dock"}}"#
    }

    /// The Mac's rows: two workspaces with its right Dock between them.
    static func reply(dockKind: String = "dock") -> Data {
        Data(("""
        {"ok":true,"data":{"registry_id":"reg","workspace_revision":3,"workspaces":[
        """ + [
            row(1, key: "a", name: "api", kind: "normal", tab: pty(11)),
            row(2, key: "dock", name: "Dock", kind: dockKind, tab: chat(21)),
            row(3, key: "b", name: "web", kind: "normal", tab: pty(31)),
        ].joined(separator: ",") + "]}}").utf8)
    }

    @Test func theDockIsNotAWorkspaceRow() throws {
        let tree = try DaemonTree(reply: Self.reply(), macID: "mac")
        #expect(tree.workspaces.map(\.id) == ["a", "b"])
        #expect(tree.homeWorkspaces.map(\.id) == ["dock"])
        // Its chat tab stays known.
        #expect(tree.surfaces["s21"] == 21)
    }

    /// A workspace the person named "Dock" is theirs: only the kind takes a row out.
    @Test func aWorkspaceNamedDockIsARow() throws {
        let tree = try DaemonTree(reply: Self.reply(dockKind: "normal"), macID: "mac")
        #expect(tree.workspaces.map(\.id) == ["a", "dock", "b"])
        #expect(tree.homeWorkspaces.isEmpty)
    }

    @Test func theListMatchesAfterAReset() async throws {
        let projection = WorkspaceProjection()
        let tree = try await projection.reset(snapshot: Self.reply(), macID: "mac")
        #expect(tree.workspaces.map(\.id) == ["a", "b"])
    }

    /// A Dock made before the kind is listed until the Mac's window record marks it; the change
    /// takes its row out at once, and a later workspace does not bring it back.
    @Test func aDockMarkedLaterLeavesTheList() async throws {
        let projection = WorkspaceProjection()
        let before = try await projection.reset(snapshot: Self.reply(dockKind: "normal"), macID: "mac")
        #expect(before.workspaces.map(\.id) == ["a", "dock", "b"])
        func event(_ kind: DaemonTreeDelta.Kind, workspace: Int, index: Int? = nil, entity: String, revision: Int) -> DaemonEvent {
            .delta(DaemonTreeDelta(kind: kind, workspace: workspace, screen: nil, pane: nil, surface: nil, index: index,
                                   entity: Data(entity.utf8), workspaceRevision: revision, registryID: "reg"))
        }
        let marked = try await projection.apply(
            event(.workspaceChanged, workspace: 2, index: 1, entity: Self.row(2, key: "dock", name: "Dock", kind: "dock", tab: Self.chat(21)), revision: 4),
            agents: AgentStates(), activity: [:])
        #expect(marked?.tree.workspaces.map(\.id) == ["a", "b"])
        #expect(marked?.tree.homeWorkspaces.map(\.id) == ["dock"])
        let added = try await projection.apply(
            event(.workspaceAdded, workspace: 4, index: 0, entity: Self.row(4, key: "new", name: "new", kind: "normal", tab: Self.pty(41)), revision: 5),
            agents: AgentStates(), activity: [:])
        #expect(added?.tree.workspaces.map(\.id) == ["new", "a", "b"])
    }
}
