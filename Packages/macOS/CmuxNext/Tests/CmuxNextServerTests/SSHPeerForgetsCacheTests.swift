import CmuxNextRemote
@testable import CmuxNextServer
import Testing

@MainActor
struct SSHPeerForgetsCacheTests {
    @Test func connectedSkipsWorkWhenNoUndoableForgetMatchesMachine() async throws {
        let forgets = SSHPeerForgets(cli: nil, environment: { [:] })
        var removed: [String] = []
        forgets.remove = { matches in
            removed.append(contentsOf: ["leo@studio.example", "leo@gpu.example"].filter(matches))
        }

        // Empty map: connected is a pure no-op.
        forgets.connected("m-unknown")
        #expect(forgets.connectedMutationCount == 0)

        let studio = try SSHDestination(parsing: "leo@studio.example")
        let gpu = try SSHDestination(parsing: "leo@gpu.example")
        let pendingStudio = forgets.hide(machineID: "m-studio", label: "studio", destination: studio, fields: [:], sessionID: nil)
        let pendingStudioSecond = forgets.hide(machineID: "m-studio", label: "studio-2", destination: studio, fields: [:], sessionID: "s2")
        let pendingGPU = forgets.hide(machineID: "m-gpu", label: "gpu", destination: gpu, fields: [:], sessionID: nil)

        // Unrelated machine connect skips mutation and keeps existing holds intact.
        forgets.connected("m-other")
        #expect(forgets.connectedMutationCount == 0)
        await forgets.removePeers(at: studio) { true }
        #expect(removed.isEmpty)

        // Ending one of two studio forgets keeps the second active.
        forgets.ended(pendingStudio)
        await forgets.removePeers(at: studio) { true }
        #expect(removed.isEmpty)

        // Connecting m-studio clears its remaining token without disturbing m-gpu.
        forgets.connected("m-studio")
        #expect(forgets.connectedMutationCount == 1)
        await forgets.removePeers(at: studio) { true }
        #expect(removed == ["leo@studio.example"])

        await forgets.removePeers(at: gpu) { true }
        #expect(removed == ["leo@studio.example"])

        // Ending the already-cleared token is a safe no-op; ending m-gpu releases its route.
        forgets.ended(pendingStudioSecond)
        forgets.ended(pendingGPU)
        forgets.connected("m-gpu")
        #expect(forgets.connectedMutationCount == 1)
        await forgets.removePeers(at: gpu) { true }
        #expect(removed == ["leo@studio.example", "leo@gpu.example"])
    }

    @Test func sameRouteShortCircuitsOnPortAndUserAndMatchesHostCaseInsensitively() throws {
        let base = try SSHDestination(parsing: "leo@Studio.Example")
        let lower = try SSHDestination(parsing: "leo@studio.example")
        let otherUser = try SSHDestination(parsing: "root@studio.example")
        let otherPort = try SSHDestination(parsing: "leo@studio.example:2222")

        #expect(SSHPeerForgets.sameRoute(base, lower))
        #expect(!SSHPeerForgets.sameRoute(base, otherUser))
        #expect(!SSHPeerForgets.sameRoute(base, otherPort))
    }
}
