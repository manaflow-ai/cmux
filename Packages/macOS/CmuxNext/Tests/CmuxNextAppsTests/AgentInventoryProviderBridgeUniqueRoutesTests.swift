@testable import CmuxNextApps
@testable import CmuxNextDaemon
import Foundation
import Testing

@MainActor
struct AgentInventoryProviderBridgeUniqueRoutesTests {
    private static func makeConnection(_ label: String) -> DaemonConnection {
        DaemonConnection(
            endpoint: DaemonEndpoint(socketPath: "/tmp/cmux-unique-routes-\(label)-\(UUID().uuidString).sock"),
            configuration: .init(requiredCapabilities: [], terminalEnvironment: nil)
        )
    }

    private static func makeEvents(stamped: Bool) -> DaemonSideEvents {
        let events = DaemonSideEvents()
        if stamped {
            let identity = DaemonIdentity(generation: DaemonGeneration(rawValue: "gen-1"))
            let envelope = DaemonEventEnvelope(
                sequence: (1 << 40) | 1,
                event: .connected(identity, generationChanged: false),
                sourceID: UUID()
            )
            events.noteControl(envelope)
        }
        return events
    }

    @Test func uniqueAdmittedRoutesFiltersDuplicatesAndUnstampedRoutesInLinearTime() {
        let c1 = Self.makeConnection("c1")
        let c2 = Self.makeConnection("c2")
        let c3 = Self.makeConnection("c3")
        let c4 = Self.makeConnection("c4")
        let c5 = Self.makeConnection("c5")

        let stamped = Self.makeEvents(stamped: true)
        let unstamped = Self.makeEvents(stamped: false)

        // Unique & stamped -> kept.
        let good = AgentInventoryWatchRoute(machine: "machine_1", connection: c1, epoch: 1, events: stamped)
        // Unstamped -> excluded.
        let noStamp = AgentInventoryWatchRoute(machine: "machine_2", connection: c2, epoch: 1, events: unstamped)
        // Duplicate machine (even if one is unstamped) -> both excluded.
        let dupMachineA = AgentInventoryWatchRoute(machine: "machine_3", connection: c3, epoch: 1, events: stamped)
        let dupMachineB = AgentInventoryWatchRoute(machine: "machine_3", connection: c4, epoch: 2, events: unstamped)
        // Duplicate connection across two machines -> both excluded.
        let dupConnA = AgentInventoryWatchRoute(machine: "machine_4", connection: c5, epoch: 1, events: stamped)
        let dupConnB = AgentInventoryWatchRoute(machine: "machine_5", connection: c5, epoch: 1, events: stamped)

        let unique = AgentInventoryProviderBridge.uniqueAdmittedRoutes([
            good, noStamp, dupMachineA, dupMachineB, dupConnA, dupConnB,
        ])
        #expect(unique == [good])
        #expect(AgentInventoryProviderBridge.uniqueAdmittedRoutes([]).isEmpty)
    }
}
