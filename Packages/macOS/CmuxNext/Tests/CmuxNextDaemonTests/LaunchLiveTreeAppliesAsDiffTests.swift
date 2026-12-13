@testable import CmuxNextDaemon
import Foundation
import Testing

/// A relaunch draws the daemon's launch snapshot first (`applyProvisional`), then the daemon's first live tree
/// arrives. The live tree of the same daemon (the generation and registry the launch snapshot names) applies as a
/// diff against the launch snapshot: only the workspaces that differ are applied and indexed again. Before, the first
/// live tree always applied in full: every record of the session applied, indexed and laid a second time on the
/// main thread right after the first frame (measured in a NIGHTLY launch of 1,484 workspaces, 2026-12-06).
///
/// Counts, never times, at 200 and 2,000 workspaces: the records the live apply indexes are those of the workspaces
/// that changed, the same number at both sizes.
@MainActor @Suite struct LaunchLiveTreeAppliesAsDiffTests {
    nonisolated static let sizes = [200, 2_000]

    /// `count` workspaces of one screen, one pane and two tabs, of daemon `generation`; workspace `renamed`'s first
    /// tab has another title.
    static func tree(_ count: Int, generation: String? = "gen-1", renamed: Int? = nil) -> DaemonTree {
        DaemonTree(generation: generation.map { DaemonGeneration(rawValue: $0) }, registryID: generation == nil ? nil : "registry-1",
                   workspaceRevision: 1, workspaces: (1...count).map { w in
            let base = UInt64(w) * 10
            let pane = PaneSnapshot(id: PaneID(rawValue: UInt64(w)), tabs: [
                TabSnapshot(surface: SurfaceID(rawValue: base), title: w == renamed ? "renamed" : "shell"),
                TabSnapshot(surface: SurfaceID(rawValue: base + 1), title: "shell"),
            ])
            let screen = ScreenSnapshot(id: ScreenID(rawValue: UInt64(w)), layout: .leaf(pane.id), panes: [pane])
            return WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(w)), key: WorkspaceKey(rawValue: "ws-\(w)"), name: "w\(w)", screens: [screen])
        })
    }

    /// The launch snapshot shown, then the daemon connected: what a relaunch holds when the first live tree arrives.
    static func relaunched(_ count: Int, generation: String? = "gen-1") -> DaemonStore {
        let store = DaemonStore()
        store.applyProvisional(snapshot: tree(count, generation: generation))
        _ = store.apply(.connected(DaemonIdentity(generation: "gen-1"), generationChanged: false))
        return store
    }

    /// Applies `live` as the resync does (the comparison off the main thread, then the apply) and returns the
    /// records the apply indexed and the workspace snapshots the main thread walked for it.
    static func applyLive(_ live: DaemonTree, to store: DaemonStore) async -> (indexed: Int, walkedOnMain: Int) {
        let (indexed, walked) = (store.index.indexedRecords, store.snapshotWorkspacesWalkedOnMain)
        let diff = await store.snapshotDiff(of: live)
        store.apply(snapshot: live, diff: diff)
        return (store.index.indexedRecords - indexed, store.snapshotWorkspacesWalkedOnMain - walked)
    }

    /// One workspace: itself, its screen, its pane and its two tabs.
    static let recordsOfOneWorkspace = 5

    @Test(arguments: sizes)
    func theFirstLiveTreeOfTheSameDaemonAppliesOnlyTheWorkspaceThatDiffers(_ count: Int) async throws {
        let store = Self.relaunched(count)
        let untouched = try #require(store.workspace(handle: WorkspaceHandle(rawValue: UInt64(count))))
        let changed = try #require(store.workspace(handle: 7))

        let work = await Self.applyLive(Self.tree(count, renamed: 7), to: store)

        #expect(store.isLoaded && !store.isProvisional)
        #expect(store.tab(surface: 70)?.titleText == "renamed", "the live tree's change did not apply")
        #expect(store.workspace(handle: 7) === changed && store.workspace(handle: WorkspaceHandle(rawValue: UInt64(count))) === untouched,
                "the live tree replaced a workspace record")
        #expect(work.indexed == Self.recordsOfOneWorkspace,
                "the first live tree indexed \(work.indexed) records among \(count) workspaces; one workspace changed (\(Self.recordsOfOneWorkspace) records)")
        #expect(work.walkedOnMain == 0, "the main thread compared \(work.walkedOnMain) workspace snapshots for the first live tree")
    }

    @Test(arguments: sizes)
    func aLiveTreeEqualToTheLaunchSnapshotIndexesNothing(_ count: Int) async {
        let store = Self.relaunched(count)
        let work = await Self.applyLive(Self.tree(count), to: store)
        #expect(store.isLoaded && !store.isProvisional)
        #expect(work.indexed == 0, "a live tree equal to the launch snapshot indexed \(work.indexed) records among \(count) workspaces")
    }

    /// Another daemon (it restarted while the app was closed), or a launch snapshot that names none: nothing vouches
    /// for the records, so the first live tree applies in full, as before.
    @Test func theFirstLiveTreeOfAnotherDaemonAppliesInFull() async {
        let count = 200
        let other = Self.relaunched(count)
        var live = Self.tree(count, generation: "gen-2", renamed: 7)
        var work = await Self.applyLive(live, to: other)
        #expect(work.indexed >= count * Self.recordsOfOneWorkspace, "another daemon's tree applied as a diff: \(work.indexed) records")
        #expect(other.tab(surface: 70)?.titleText == "renamed")

        let unnamed = Self.relaunched(count, generation: nil)
        live = Self.tree(count, generation: "gen-1", renamed: 7)
        work = await Self.applyLive(live, to: unnamed)
        #expect(work.indexed >= count * Self.recordsOfOneWorkspace, "a launch snapshot that names no daemon vouched for the records: \(work.indexed)")
        #expect(unnamed.tab(surface: 70)?.titleText == "renamed")
    }
}
