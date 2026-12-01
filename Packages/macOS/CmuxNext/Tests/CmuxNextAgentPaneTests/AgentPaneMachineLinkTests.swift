import CmuxNextDaemon
import CmuxNextSettings
import Observation
import Testing
@testable import CmuxNextAgentPane

/// The composer strip's machine dot (`machineLink`, the sidebar header's same word) and the
/// reconnect a chat's use of a down machine runs (Leo, 2026-10-28: "as if you were working on your
/// own computer, but now it's remote").
@MainActor @Suite(.serialized)
struct AgentPaneMachineLinkTests {

    private struct Down: Error {}

    private actor Calls {
        var endpoint = 0
        var reconnect: [String] = []
        func tapEndpoint() -> Int { endpoint += 1; return endpoint }
        func tapReconnect(_ machine: String) { reconnect.append(machine) }
    }

    /// A connection to a down machine (its endpoint, its socket or its handshake failing) reconnects
    /// it once and goes on; a machine that does not come back fails as it did, and a connection
    /// that works never reconnects.
    @Test func aDownMachineReconnectsOnUse() async throws {
        let calls = Calls()
        let socket = DaemonEndpoint(socketPath: "/tmp/acpmux-test.sock")
        let comesBack = try await AgentSessionAttachClient.retrying({ _ in
            if await calls.tapEndpoint() == 1 { throw Down() }
            return socket
        }, reconnect: { await calls.tapReconnect("box"); return true })
        #expect(comesBack == socket)
        #expect(await calls.reconnect == ["box"])

        await #expect(throws: Down.self) {
            try await AgentSessionAttachClient.retrying({ _ throws -> DaemonEndpoint in throw Down() }, reconnect: { false })
        }

        let up = Calls()
        let fine = try await AgentSessionAttachClient.retrying({ _ in socket }, reconnect: { await up.tapReconnect("box"); return true })
        #expect(fine == socket)
        #expect(await up.reconnect.isEmpty)
    }

    }

}
