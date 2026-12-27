import AppKit
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import CmuxNextRemote
import Foundation
import Testing

/// Another machine's private workspaces belong to that machine's app: no window here lists one, and neither the
/// discard of an incognito window nor a quit here closes one.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct OtherMacPrivateWorkspaceTests {
    @Test func aPrivateWorkspaceThereIsNeitherShownNorClosedHere() async throws {
        try await CrossMachineTabMoveTests.withMachines { world in
            let store = world.machine.daemon.store, windows = world.services.windows
            let there = try #require(world.machine.daemon.connection)
            let made = try await there.state.createWorkspace(name: "Private there", ephemeral: true, terminal: true, focus: false)
            @MainActor func row() -> WorkspaceModel? { store.workspaces.first { $0.resourceID == made.workspaceID } }
            let deadline = ContinuousClock.now + .seconds(20)
            while row()?.ephemeral != true, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(50)) }
            let secret = try #require(row(), "the other machine has no private workspace")
            #expect(secret.ephemeral)
            windows.reconcileMembership()
            #expect(windows.registry.value.owner(of: secret.id) == nil, "a window here lists the other machine's private workspace")
            #expect(!world.services.machines.allWorkspaces(for: .show).contains { $0.0 === secret })
            #expect(windows.registry.value.owner(of: world.target.id) != nil, "the other machine's normal workspace is not listed")

            windows.discard([secret.id])
            try await world.machine.daemon.appliedThroughSyncBarrier()
            #expect(row() != nil, "a discard here closed the other machine's private workspace")
            await windows.closeIncognitoWindowsForTermination()
            try await world.machine.daemon.appliedThroughSyncBarrier()
            #expect(row() != nil, "the quit of this app closed the other machine's private workspace")
        }
    }
}
