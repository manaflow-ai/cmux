@testable import CmuxNextDaemon
import Foundation
import Testing

/// A connect asks the daemon for the whole tree (`list-workspaces`) once. The reply grows with the session (6.8 MB at
/// 1,484 workspaces, 0.2 to 0.46 s of the daemon), and a connect sent two: the store's snapshot, and the kept-tab
/// relaunch's own read of the same tree (`DaemonConnection.relaunchKeptTabs`). Counted, not timed, on a real daemon.
@Suite(.enabled(if: RealBinary.isBranchBuild, "needs the same-tree cmux-tui (scripts/cmux-next/pin-cmux-tui.sh fetch)"), .serialized)
struct OneTreeRequestPerConnectTests {
    /// The store's snapshot came first (the launch: the prestart's prefetch): the relaunch reads its tree.
    @Test(.timeLimit(.minutes(2)))
    func theKeptTabRelaunchAfterTheStoresSnapshotSendsNoSecondTreeRequest() async throws {
        let h = try await BranchDaemonHarness.start()
        defer { try? FileManager.default.removeItem(at: h.root) }
        do {
            try await h.store.waitUntil("the first tree", timeout: .seconds(20)) { h.store.isLoaded }
            let before = await h.connection.treeRequests
            #expect(before == 1, "the store's first snapshot sent \(before) whole-tree requests")
            let result = try await h.connection.relaunchKeptTabs()
            #expect(result.failures.isEmpty)
            let after = await h.connection.treeRequests
            #expect(after == before, "the kept-tab relaunch sent \(after - before) whole-tree requests of its own")
            // Not the connect's relaunch any more: the tree as it is now.
            _ = try await h.connection.relaunchKeptTabs()
            let later = await h.connection.treeRequests
            #expect(later == before + 1, "a later relaunch must read the tree again")
        } catch {
            await h.stop()
            throw error
        }
        await h.stop()
    }

    /// The relaunch came first (a reconnect: `didConnect` runs it before the store's resync): the store's snapshot
    /// takes the tree the relaunch fetched.
    @Test(.timeLimit(.minutes(2)))
    func theStoresSnapshotAfterTheKeptTabRelaunchSendsNoSecondTreeRequest() async throws {
        let binary = try #require(RealBinary.url)
        let id = UUID().uuidString.prefix(8).lowercased()
        let root = URL(fileURLWithPath: "/tmp/cnd-one-tree-\(id)")
        defer { try? FileManager.default.removeItem(at: root) }
        var configuration = DaemonLauncher.Configuration(binary: binary, session: "cnd-one-tree-\(id)", stateDirectory: root.appendingPathComponent("state"))
        if RealBinary.isBranchBuild { configuration.exitWithProcess = ProcessInfo.processInfo.processIdentifier }
        let base = ProcessInfo.processInfo.environment
        let environment = LoginEnvironment.shared.daemonEnvironment(login: nil, base: base, overrides: [:])
        let launcher = DaemonLauncher(configuration: configuration, environment: { environment })
        _ = try await launcher.ensure()
        let connection = DaemonConnection(configuration: BranchDaemonHarness.configuration(), endpointProvider: launcher.endpointProvider)
        _ = try await connection.start()
        _ = try await connection.relaunchKeptTabs()
        let afterRelaunch = await connection.treeRequests
        #expect(afterRelaunch == 1, "the relaunch sent \(afterRelaunch) whole-tree requests")
        let snapshot = try await connection.snapshot()
        let afterSnapshot = await connection.treeRequests
        #expect(afterSnapshot == 1, "the store's snapshot after the relaunch sent a whole-tree request of its own")
        #expect(snapshot.tree.workspaces.count >= 0)
        _ = await connection.endSessionsAndStop(keepingLayout: false)
    }
}
