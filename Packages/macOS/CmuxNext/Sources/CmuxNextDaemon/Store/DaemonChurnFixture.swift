import CmuxNextCompat
#if DEBUG || CMUX_BENCH_HOOKS
import Foundation

/// `debug.cloud_machine_fixture {churn}` (DEBUG builds; scripts/cmux-next/machine-churn-bench.py): a remote machine whose link
/// drops and comes back. Leo's NIGHTLY of 2026-11-29 listed 649 machines whose links restarted a few times a minute
/// ("cmux is chugging rn and has been for the past few hours"); each restart is one change of one machine's store.
/// A fixture machine's store holds one workspace on one terminal and flips between connected and a failed link.
/// The call: `machines` adds that many fixture SSH machines, `flip` flips that many links in turn from fixture machine
/// `from`, and `spans` answers the sidebar rows passes (`sidebar.pass`) and their main-thread ms since the last read.
@MainActor
public struct DaemonChurnFixture {
    public init() {}
    /// Seeds `store` as fixture machine `index`: its tree, its handshake and a connected link.
    public static func seed(_ store: DaemonStore, index: Int) {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [TabSnapshot(surface: SurfaceID(rawValue: 1), title: "zsh")])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        store.apply(snapshot: DaemonTree(registryID: "s-churn-\(index)", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "churn-\(index)"), name: "churn \(index)", screens: [screen]),
        ]))
        guard let identity = identity(index) else { return }
        store.noteHandshake(identity)
        store.connectionState = .connected(identity)
    }

    /// Flips fixture machine `index`'s link: a connected one fails, a failed one connects again (one change each).
    public static func flip(_ store: DaemonStore, index: Int) {
        if case .connected = store.connectionState {
            store.markFailed("link dropped")
        } else if let identity = identity(index) {
            store.connectionState = .connected(identity)
        }
    }

    /// Applies fixture machine `index`'s tree again with its workspace named `name` on `tabs` terminals, as its
    /// daemon's next snapshot would (`debug.sidebar_conformance {machine: {rename}}`).
    public static func rename(_ store: DaemonStore, index: Int, name: String, tabs: Int) {
        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: (0..<max(1, tabs)).map { TabSnapshot(surface: SurfaceID(rawValue: UInt64(clamping: $0 + 1)), title: "zsh") })
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        store.apply(snapshot: DaemonTree(registryID: "s-churn-\(index)", workspaces: [
            WorkspaceSnapshot(id: WorkspaceHandle(rawValue: 1), key: WorkspaceKey(rawValue: "churn-\(index)"), name: name, screens: [screen]),
        ]))
    }

    private nonisolated static func identity(_ index: Int) -> DaemonIdentity? {
        try? JSONCoders.decode(DaemonIdentity.self, from: Data(#"{"app":"cmux-tui","protocol":1,"session":"s-churn-\#(index)","generation":"g1"}"#.utf8))
    }
}
#endif
