import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// Home stays the window's workspace while another client creates or closes a workspace in the
/// background (a Chief's helper workspace, `cmux workspace create --empty`, `cmux workspace X close`).
/// The window jumped from Home to its first regular workspace on each such list change; with a
/// regular workspace selected nothing moved.
@MainActor @Suite(.serialized, .closesItsWindows)
struct HomeStaysSelectedOnBackgroundListChangeTests {
    @Test func backgroundCreateAndCloseKeepHomeSelected() async throws {
        let keys = ["k0", "k1", "home"]
        let fixture = try await SidebarMultiViewWindowTests.Fixture(keys: keys, tree: Self.tree(keys))
        defer { fixture.close() }
        let windows = fixture.services.windows

        windows.show(workspaceID: "home", in: fixture.state, from: .thisWindow)
        fixture.controller.showWorkspace(requested: fixture.state.workspaceID)
        fixture.frame()
        try #require(fixture.state.workspaceID == "home", "the test needs Home selected, got \(fixture.state.workspaceID ?? "nil")")

        // A background create (no focus): the daemon lists one more workspace.
        fixture.services.machines.local.store.apply(snapshot: Self.tree(keys + ["k2"]))
        fixture.frame()
        #expect(fixture.state.workspaceID == "home", "a background create moved the window to \(fixture.state.workspaceID ?? "nil")")
        #expect(fixture.state.page == nil || fixture.state.page == .home, "a background create changed the page")

        // A background close of another workspace.
        fixture.services.machines.local.store.apply(snapshot: Self.tree(["k1", "home", "k2"]))
        fixture.frame()
        #expect(fixture.state.workspaceID == "home", "a background close moved the window to \(fixture.state.workspaceID ?? "nil")")
    }

    /// `keys` as the fixture's tree, the one named `home` of kind `home`.
    static func tree(_ keys: [String]) -> DaemonTree {
        var tree = SidebarMultiViewWindowTests.Fixture.tree(keys)
        tree.workspaces = tree.workspaces.map { workspace in
            var workspace = workspace
            if workspace.key?.rawValue == "home" { workspace.kind = "home" }
            return workspace
        }
        return tree
    }
}
