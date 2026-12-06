#if DEBUG
import AppKit
import CmuxNextBridge
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextRemote
import Foundation
import Testing

@MainActor
struct WorkspaceAutoNameMembershipTests {
    @Test(.timeLimit(.minutes(1)))
    func addingAWorkspaceReadsOnlyItsDaemonAndReorderingReadsNeither() async throws {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        let host = try SSHHost(destination: SSHDestination(parsing: "test@workspace-naming.invalid")).named("Naming test")
        let remote = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                       paths: SSHPaths(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)),
                                       environment: { [:] }, mainWork: services.mainWork)
        services.machines.add(remote)

        let localStore = services.daemon.store
        let remoteStore = remote.daemon.store
        let local = [Self.workspace(1), Self.workspace(2)]
        let remoteWorkspaces = (3...1_002).map(Self.workspace)
        let generation = DaemonGeneration(rawValue: "naming-test")
        for store in [localStore, remoteStore] {
            store.noteHandshake(DaemonIdentity(capabilities: [DaemonCapability.workspaceNameSource.rawValue],
                                               generation: generation))
        }
        localStore.apply(snapshot: DaemonTree(generation: generation, workspaces: local))
        remoteStore.apply(snapshot: DaemonTree(generation: generation, workspaces: remoteWorkspaces))

        let reads = WorkspaceListReads()
        let task = DaemonStore.$onWorkspaceListRead.withValue({ reads.record($0) }) {
            WorkspaceAutoNameWiring(services: services).startFollowing()
        }
        defer { task.cancel() }
        try #require(await Self.waitUntil { reads[localStore] > 0 && reads[remoteStore] > 0 })

        let initialLocalReads = reads[localStore]
        let initialRemoteReads = reads[remoteStore]
        localStore.apply(snapshot: DaemonTree(generation: generation, workspaces: local.reversed()))
        // Give an unexpected reorder wake a chance to reach the naming task.
        try await Task.sleep(for: .milliseconds(250))
        let reorderReads = (reads[localStore] - initialLocalReads, reads[remoteStore] - initialRemoteReads)

        let afterReorderLocal = reads[localStore]
        let afterReorderRemote = reads[remoteStore]
        localStore.apply(snapshot: DaemonTree(generation: generation, workspaces: local + [Self.workspace(1_003)]))
        try #require(await Self.waitUntil { reads[localStore] > afterReorderLocal })
        let addReads = (reads[localStore] - afterReorderLocal, reads[remoteStore] - afterReorderRemote)

        print("AUTO-NAME-MEMBERSHIP reorder local=\(reorderReads.0) remote=\(reorderReads.1) add local=\(addReads.0) remote=\(addReads.1) remote_workspaces=\(remoteWorkspaces.count)")
        #expect(reorderReads.0 == 0)
        #expect(reorderReads.1 == 0)
        #expect(addReads.0 == 1)
        #expect(addReads.1 == 0)
        task.cancel()
        await task.value
    }

    private static func workspace(_ id: Int) -> WorkspaceSnapshot {
        WorkspaceSnapshot(id: WorkspaceHandle(rawValue: UInt64(id)), key: WorkspaceKey(rawValue: "auto-name-\(id)"),
                          name: "Named \(id)", nameSource: .user, screens: [])
    }

    private static func waitUntil(_ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        return condition()
    }
}

@MainActor
private final class WorkspaceListReads {
    private var counts: [ObjectIdentifier: Int] = [:]

    subscript(store: DaemonStore) -> Int {
        counts[ObjectIdentifier(store), default: 0]
    }

    func record(_ store: DaemonStore) {
        counts[ObjectIdentifier(store), default: 0] += 1
    }
}
#endif
