import AppKit
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextRemote
import Foundation
import Observation
import Testing

/// `MachineRegistry.daemon(forTab:)`, `daemon(forPane:)`, `workspace(id:)` and `daemon(session:)` resolve this Mac's models by one
/// index lookup and remote ones without building `remoteDaemons` (field hang 08eb54bd9c:
/// observation state closures asked once per tab, and each ask built and freed that array).
@MainActor
struct MachineRegistryLookupTests {
    @MainActor
    private struct Fixture {
        let services: AppServices
        let remotes: [SSHMachineSession]
        let localTabs: [TabModel]
        let remoteTabs: [TabModel]

        init(remotes count: Int, tabs: Int) throws {
            _ = NSApplication.shared
            services = AppServices(environment: AppEnvironment.current([:]))
            var remotes: [SSHMachineSession] = []
            for i in 0..<count {
                let host = try SSHHost(destination: SSHDestination(parsing: "test@lookup-\(i).invalid")).named("Lookup \(i)")
                let remote = SSHMachineSession(host: host, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                               paths: SSHPaths(root: FileManager.default.temporaryDirectory
                                                   .appendingPathComponent("cn-lookup-unused-\(UUID().uuidString)")),
                                               environment: { [:] }, mainWork: services.mainWork)
                services.machines.add(remote)
                remotes.append(remote)
            }
            self.remotes = remotes
            let tree = Self.tree(tabs: tabs)
            services.daemon.store.apply(snapshot: tree)
            for remote in remotes { remote.daemon.store.apply(snapshot: tree) }
            localTabs = services.daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
            remoteTabs = try #require(remotes.last).daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs)
            try #require(localTabs.count == tabs && remoteTabs.count == tabs)
        }

        /// One workspace whose one pane holds `tabs` tabs.
        static func tree(tabs: Int) -> DaemonTree {
            let pane = PaneSnapshot(id: 1, tabs: (0..<tabs).map { TabSnapshot(surface: SurfaceID(rawValue: UInt64($0 + 1)), tabResourceID: ResourceID(rawValue: "tab_\($0)"), title: "Tab \($0)") })
            let screen = ScreenSnapshot(id: 1, layout: .leaf(1), panes: [pane])
            return DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "Lookup", screens: [screen])])
        }
    }

    @Test func eachModelResolvesToTheMachineThatListsIt() throws {
        let fixture = try Fixture(remotes: 3, tabs: 20)
        let machines = fixture.services.machines
        let last = try #require(fixture.remotes.last)
        for tab in fixture.localTabs { #expect(machines.daemon(forTab: tab) === machines.local) }
        for tab in fixture.remoteTabs { #expect(machines.daemon(forTab: tab) === last.daemon) }
        let localPane = try #require(machines.local.store.workspaces.first?.screens.first?.panes.first)
        let remotePane = try #require(last.daemon.store.workspaces.first?.screens.first?.panes.first)
        #expect(machines.daemon(forPane: localPane) === machines.local)
        #expect(machines.daemon(forPane: remotePane) === last.daemon)
        let remoteWorkspace = try #require(last.daemon.store.workspaces.first)
        #expect(machines.daemon(holding: remoteWorkspace) === last.daemon)
        // A model no machine lists still falls back to this Mac, as before.
        let elsewhere = DaemonStore()
        elsewhere.apply(snapshot: Fixture.tree(tabs: 1))
        let orphan = try #require(elsewhere.workspaces.first?.screens.first?.panes.first?.tabs.first)
        #expect(machines.daemon(forTab: orphan) === machines.local)
    }

    @Test func actionMachineNamesResolveLikePickerMachineIDs() throws {
        let fixture = try Fixture(remotes: 1, tabs: 1)
        let machines = fixture.services.machines
        let remote = try #require(fixture.remotes.first)
        let names = [remote.machineID, remote.host.label, remote.host.destination.displayName,
                     remote.host.destination.description, remote.host.destination.sshArgument, " LOOKUP-0.INVALID. "]
        for name in names {
            #expect(machines.machineID(peer: name) == remote.machineID, "\(name) did not resolve")
            #expect(machines.machineID(peer: name).flatMap { machines.daemon(machine: $0) } === remote.daemon, "\(name) did not reach its daemon")
        }
        #expect(machines.machineID(peer: "missing-machine") == nil)
        #expect(machines.machineID(peer: " ") == nil)
        let source = PaletteSourcesBridge.targetSource(fixture.services)
        #expect(source.targets(of: .machine, for: "workspace.newOnMachine").map(\.id) == [MachineRegistry.localID])
        #expect(source.targets(of: .machine, for: "remote.newWorkspace").map(\.id) == [remote.machineID])
    }

    @Test func aSharedMachineNameNeverSelectsTheFirstHost() throws {
        let fixture = try Fixture(remotes: 2, tabs: 1)
        let machines = fixture.services.machines
        let first = fixture.remotes[0], second = fixture.remotes[1]
        second.host = second.host.named(first.host.destination.displayName)
        #expect(machines.machineID(peer: first.host.destination.displayName) == nil)
        #expect(machines.machineID(peer: first.host.destination.host) == first.machineID)
        second.host = second.host.named(first.machineID)
        #expect(machines.machineID(peer: first.machineID) == first.machineID)
    }

    /// One computer that is both an SSH machine and a paired server under one name (the reported `devdesk`): every
    /// caller that names a peer resolves it, SSH first (the sidebar Priority tag and session link host: the SSH
    /// machine's name; the Priority origin with neither connected: the SSH machine), and the notification ring takes
    /// either id as that peer. A name two machines of one kind share means none of that kind; `ssh:` and `server:`
    /// pick a kind.
    @Test func aNameThatIsBothAnSSHMachineAndAServerResolvesSSHFirst() throws {
        let fixture = try Fixture(remotes: 2, tabs: 1)
        let machines = fixture.services.machines
        let ssh = fixture.remotes[0], other = fixture.remotes[1]
        let name = ssh.host.label
        func server(_ id: String, named: String) throws -> ServerMachineSession {
            let reach = try ServerReach(hostID: "host_\(id)", installID: "inst_\(id)", name: named, route: .overlay(linkSocket: "/tmp/cmux-lookup-\(id).sock"))
            let session = ServerMachineSession(reach: reach, binary: nil, paths: .init(root: URL(fileURLWithPath: "/tmp/cmux-lookup-unused")),
                                               environment: { [:] }, localIdentity: { nil }, mainWork: fixture.services.mainWork)
            machines.add(session)
            return session
        }
        let paired = try server("lookupshared01", named: name)
        #expect(machines.machineIDs(peer: name) == [ssh.machineID, paired.machineID])
        #expect(machines.machineID(peer: name) == ssh.machineID)
        #expect(machines.machineID(peer: " \(name.lowercased()). ") == ssh.machineID)
        #expect(machines.machineName(peer: name) == name, "Priority tag and session link host")
        #expect(machines.connectedMachineID(peer: name) == ssh.machineID, "Priority origin, neither connected")
        #expect(machines.peer(name, isMachine: ssh.machineID) && machines.peer(name, isMachine: paired.machineID), "notification ring")
        #expect(!machines.peer(name, isMachine: other.machineID))
        #expect(machines.daemon(named: name) === ssh.daemon)
        #expect(machines.machineID(peer: "server:\(name)") == paired.machineID)
        #expect(machines.machineID(peer: "SSH: \(name)") == ssh.machineID)
        #expect(machines.daemon(named: paired.machineID) === paired.daemon)
        #expect(machines.machineID(peer: "server:\(ssh.machineID)") == nil)

        // Two SSH machines share the name: the server is the one machine it means.
        other.host = other.host.named(name)
        #expect(machines.machineIDs(peer: name) == [paired.machineID])
        #expect(machines.machineName(peer: name) == name)
        // And two servers too: none.
        _ = try server("lookupshared02", named: name)
        #expect(machines.machineID(peer: name) == nil)
        #expect(machines.daemon(named: name) == nil)
    }

    /// Duress: an observation state closure that resolves every tab's daemon, as the agent tab
    /// keys do, with 8 remote machines and 2,000 tabs, 20 rounds. Before: every ask built
    /// `remoteDaemons`; after: none does. Both run here, in one harness.
    @Test func resolvingEveryTabUnderObservationBuildsNoMachineList() throws {
        let fixture = try Fixture(remotes: 8, tabs: 2_000)
        let machines = fixture.services.machines
        let tabs = fixture.localTabs + fixture.remoteTabs
        machines.local.store.resetSurfaceLookupReads()
        for remote in fixture.remotes { remote.daemon.store.resetSurfaceLookupReads() }
        func before(_ tab: TabModel) -> DaemonService {
            for daemon in machines.remoteDaemons where daemon.store.tab(surface: tab.surface) === tab { return daemon }
            return machines.local
        }
        func measure(_ resolve: (TabModel) -> DaemonService) -> Duration {
            ContinuousClock().measure {
                for _ in 0..<20 {
                    _ = withObservationTracking { tabs.reduce(0) { $0 &+ (resolve($1) === machines.local ? 1 : 0) } } onChange: {}
                }
            }
        }
        _ = measure(before)
        let old = measure(before)
        let beforeIndexedReads = machines.local.store.surfaceLookupReads + fixture.remotes.reduce(0) { $0 + $1.daemon.store.surfaceLookupReads }
        let new = measure { machines.daemon(forTab: $0) }
        let afterIndexedReads = machines.local.store.surfaceLookupReads + fixture.remotes.reduce(0) { $0 + $1.daemon.store.surfaceLookupReads }
        print("MachineRegistryLookup duress: 8 remotes, \(tabs.count) tabs x 20 rounds under observation: before \(old), after \(new), indexed reads before \(beforeIndexedReads), after \(afterIndexedReads)")
        for tab in tabs { #expect(machines.daemon(forTab: tab) === before(tab)) }
        #expect(new < old)
        #expect(afterIndexedReads == beforeIndexedReads, "owner metadata should avoid new surface-index reads")
    }

    @Test func removedTabOwnerFallsBackThroughIdentityLookup() throws {
        let fixture = try Fixture(remotes: 1, tabs: 1)
        let machines = fixture.services.machines
        let remote = try #require(fixture.remotes.first)
        let removed = try #require(fixture.remoteTabs.first)
        remote.daemon.store.apply(snapshot: DaemonTree(workspaces: []))
        machines.local.store.resetSurfaceLookupReads()
        remote.daemon.store.resetSurfaceLookupReads()

        // The old model is no longer indexed, so its direct owner is cleared and routing must
        // take the identity fallback instead of returning the removed remote daemon.
        #expect(machines.daemon(forTab: removed) === machines.local)
        #expect(machines.local.store.surfaceLookupReads + remote.daemon.store.surfaceLookupReads > 0)
    }

    /// `workspace(id:)` and `daemon(session:)` resolve a remote's model the same way, building no `remoteDaemons` or
    /// `daemons` array (field hang b3297c7c65: a tracked closure asked once per workspace, and on a miss in this Mac's
    /// store each ask built and freed that array). Before and after run here, in one harness.
    @Test func resolvingEveryRemoteWorkspaceUnderObservationBuildsNoMachineList() throws {
        let fixture = try Fixture(remotes: 8, tabs: 1)
        let machines = fixture.services.machines
        let last = try #require(fixture.remotes.last)
        let remoteID = try #require(last.daemon.store.workspaces.first?.id)
        // A workspace id this Mac does not list, as every remote one is in the field.
        let localID = try #require(machines.local.store.workspaces.first?.id)
        let ids = Array(repeating: "missing-\(UUID().uuidString)", count: 4_000) + [remoteID, localID]
        func before(_ id: String) -> (WorkspaceModel, DaemonService)? {
            if let workspace = machines.local.store.workspace(id: id) { return (workspace, machines.local) }
            return machines.remoteDaemons.lazy.compactMap { daemon in daemon.store.workspace(id: id).map { ($0, daemon) } }.first
        }
        for id in ids {
            let old = before(id), new = machines.workspace(id: id)
            #expect(old?.0 === new?.0 && old?.1 === new?.1)
        }
        #expect(machines.workspace(id: localID)?.1 === machines.local)
        #expect(machines.daemon(session: "no-such-session") == nil) // walks every machine, as before, building no list
        func measure(_ resolve: (String) -> (WorkspaceModel, DaemonService)?) -> Duration {
            ContinuousClock().measure {
                for _ in 0..<20 {
                    _ = withObservationTracking { ids.reduce(0) { $0 &+ (resolve($1) == nil ? 0 : 1) } } onChange: {}
                }
            }
        }
        _ = measure(before)
        let old = measure(before), new = measure { machines.workspace(id: $0) }
        print("MachineRegistryLookup duress (workspace id): 8 remotes, \(ids.count) ids x 20 rounds under observation: before \(old), after \(new)")
        #expect(new < old)
    }
}
