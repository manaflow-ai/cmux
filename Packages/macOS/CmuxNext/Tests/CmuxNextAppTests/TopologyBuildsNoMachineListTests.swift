import AppKit
@testable import CmuxNextApp
import CmuxNextControl
import CmuxNextRemote
import Foundation
import Observation
import Testing

/// Field hang 5a7451ac82 (Leo's NIGHTLY on cosmic-gray, 2026-11-29 22:55Z 4.4 s and 2026-11-30 02:53Z 2.7 s): the main
/// stack sat in `MachineRegistry.remoteDaemons.getter` under `ControlSnapshotPublisher.topology`, freeing the array it
/// had just built. Every topology publish built that array three times (sequences, workspaces, the "any remote loaded"
/// check): joins of three machine lists and a retain and release per machine, per publish. Now a pass walks the machines
/// with `forEachRemote` and builds none.
@MainActor
struct TopologyBuildsNoMachineListTests {
    private static func services(remotes count: Int) throws -> AppServices {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        for i in 0..<count {
            let host = try SSHHost(destination: SSHDestination(parsing: "test@topology-\(i).invalid")).named("Topology \(i)")
            services.machines.add(SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                                    paths: SSHPaths(root: FileManager.default.temporaryDirectory
                                                        .appendingPathComponent("cn-topology-unused-\(UUID().uuidString)")),
                                                    environment: { [:] }, mainWork: services.mainWork))
        }
        return services
    }

    @Test func aTopologyPassBuildsNoRemoteMachineList() throws {
        let services = try Self.services(remotes: 8)
        let machines = services.machines
        let before = machines.remoteListBuilds
        let cache = ControlWorkspaceInfoCache()
        for _ in 0..<5 {
            _ = withObservationTracking { ControlSnapshotPublisher.topology(services, cache: cache) } onChange: {}
            var sequences = ControlTopology()
            ControlSnapshotPublisher.applySequences(to: &sequences, services)
        }
        #expect(machines.remoteListBuilds == before, "a publish built remoteDaemons \(machines.remoteListBuilds - before) times")
    }

    @Test func forEachRemoteVisitsTheSameMachinesInOrder() throws {
        let machines = try Self.services(remotes: 5).machines
        var walked: [ObjectIdentifier] = []
        machines.forEachRemote { walked.append(ObjectIdentifier($0)) }
        #expect(walked == machines.remoteDaemons.map(ObjectIdentifier.init))
        #expect(machines.remoteCount == 5)
        #expect(machines.daemons.map(ObjectIdentifier.init) == [ObjectIdentifier(machines.local)] + walked)
    }

    /// Duress, one harness: a publish's three remote reads under observation at 650 machines, 200 publishes.
    /// Before: three `remoteDaemons` arrays a publish; after: three walks that build nothing.
    @Test func threeReadsAPublishAt650MachinesBuildNothing() throws {
        let machines = try Self.services(remotes: 650).machines
        func before() -> Int {
            var n = 0
            for daemon in machines.remoteDaemons where daemon.store.isLoaded { n += 1 }
            for daemon in machines.remoteDaemons where daemon.store.isLoaded { n += 1 }
            return n + (machines.remoteDaemons.contains { $0.store.isLoaded } ? 1 : 0)
        }
        func after() -> Int {
            var n = 0
            machines.forEachRemote { if $0.store.isLoaded { n += 1 } }
            machines.forEachRemote { if $0.store.isLoaded { n += 1 } }
            return n + (machines.firstRemote { $0.store.isLoaded } != nil ? 1 : 0)
        }
        func measure(_ pass: () -> Int) -> Duration {
            ContinuousClock().measure { for _ in 0..<200 { _ = withObservationTracking(pass, onChange: {}) } }
        }
        _ = measure(before); _ = measure(after)
        let old = measure(before), new = measure(after)
        print("TOPOLOGYLIST duress: 650 remotes x 200 publishes under observation: before \(old), after \(new)")
        #expect(before() == after())
        #expect(new < old)
    }
}
