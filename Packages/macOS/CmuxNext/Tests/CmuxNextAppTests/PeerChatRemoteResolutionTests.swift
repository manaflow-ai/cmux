import AppKit
import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextDaemonService
import CmuxNextPages
import CmuxNextRemote
import CmuxNextSettings
import CmuxNextTabs
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDaemon
@testable import CmuxNextDiff

/// A peer chat mirrored into a local workspace resolves its remote machine and git/diff link
/// strictly by canonical route identity (never user-editable sidebar labels), fails closed on
/// ambiguous or unknown peers, and never falls through to this Mac's local filesystem.
@MainActor
@Suite(.serialized)
struct PeerChatRemoteResolutionTests {
    init() { _ = NSApplication.shared }

    @Test func canonicalPeerResolutionMatchesRouteHostAndRefusesLabelsAndAmbiguity() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.agentTabs.localHost = "install:this-mac"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peer-res-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        // Unique SSH machine: route host "move-vm.invalid" (displayName "move-vm"), sidebar label "Move VM".
        let unique = try CloudFileRoutingTests.remoteMachine(services, root: root.appendingPathComponent("unique"))
        services.machines.add(unique)

        // Two distinct SSH sessions sharing the same route host ("dup-vm.invalid"): must fail closed.
        let dupHostA = try SSHHost(destination: SSHDestination(parsing: "alice@dup-vm.invalid")).named("Dup A")
        let dupHostB = try SSHHost(destination: SSHDestination(parsing: "bob@dup-vm.invalid")).named("Dup B")
        let dupA = SSHMachineSession(host: dupHostA, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                     paths: SSHPaths(root: root.appendingPathComponent("dupA")), environment: { [:] }, mainWork: services.mainWork)
        let dupB = SSHMachineSession(host: dupHostB, binary: URL(fileURLWithPath: "/usr/bin/false"),
                                     paths: SSHPaths(root: root.appendingPathComponent("dupB")), environment: { [:] }, mainWork: services.mainWork)
        services.machines.add(dupA)
        services.machines.add(dupB)

        // Direct canonicalPeerMachineID checks: exact canonical host/route succeeds; short host, sidebar label & duplicate host return nil.
        #expect(services.machines.canonicalPeerMachineID(peer: "move-vm.invalid") == unique.machineID)
        #expect(services.machines.canonicalPeerMachineID(peer: "move-vm") == nil, "short-host guess must never authorize routing")
        #expect(services.machines.canonicalPeerMachineID(peer: "Move VM") == nil, "sidebar label alone must never authorize routing")
        #expect(services.machines.canonicalPeerMachineID(peer: "dup-vm.invalid") == nil, "ambiguous duplicate host must fail closed")
        #expect(services.machines.canonicalPeerMachineID(peer: "alice@dup-vm.invalid") == dupA.machineID)

        let routeTabID = "peer-route-tab", routeSession = "peer-route-\(UUID().uuidString)"
        let labelTabID = "peer-label-tab", labelSession = "peer-label-\(UUID().uuidString)"
        let dupTabID = "peer-dup-tab", dupSession = "peer-dup-\(UUID().uuidString)"
        let localTabID = "local-chat-tab", localSession = "local-sess-\(UUID().uuidString)"

        func makeTab(_ surface: UInt64, _ id: String, _ session: String) -> TabSnapshot {
            var snap = TabSnapshot(surface: SurfaceID(rawValue: surface), tabResourceID: ResourceID(rawValue: id), kind: .conversation, title: id)
            snap.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: session))
            return snap
        }

        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [
            makeTab(10, routeTabID, routeSession),
            makeTab(11, labelTabID, labelSession),
            makeTab(12, dupTabID, dupSession),
            makeTab(13, localTabID, localSession),
        ])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [WorkspaceSnapshot(id: 1, key: nil, name: "local", screens: [screen])]))

        services.agentLanes.lanes[routeSession] = AgentActivityLane(id: routeSession, name: "move-vm.invalid/w", title: "w", peer: "move-vm.invalid", parent: nil, state: .idle, since: nil, error: nil)
        services.agentLanes.lanes[labelSession] = AgentActivityLane(id: labelSession, name: "Move VM/w", title: "w", peer: "Move VM", parent: nil, state: .idle, since: nil, error: nil)
        services.agentLanes.lanes[dupSession] = AgentActivityLane(id: dupSession, name: "dup-vm.invalid/w", title: "w", peer: "dup-vm.invalid", parent: nil, state: .idle, since: nil, error: nil)
        services.agentLanes.lanes[localSession] = AgentActivityLane(id: localSession, name: "local/w", title: "w", peer: nil, parent: nil, state: .idle, since: nil, error: nil)
        defer {
            for s in [routeSession, labelSession, dupSession, localSession] { services.agentLanes.lanes[s] = nil }
        }

        let diff = DiffPageService(services: services)
        let routeTab = try #require(services.daemon.store.tab(idOrResource: routeTabID))
        let labelTab = try #require(services.daemon.store.tab(idOrResource: labelTabID))
        let dupTab = try #require(services.daemon.store.tab(idOrResource: dupTabID))
        let localTab = try #require(services.daemon.store.tab(idOrResource: localTabID))

        // Canonical route match resolves remote machine and git/diff link.
        let expectedLink = services.agentGit.link(for: unique.daemon)
        #expect(services.agentTabs.remoteMachineID(of: routeTabID, machine: MachineRegistry.localID) == unique.machineID)
        #expect(services.agentTabs.gitLinkScoped?(AgentTabKey(machine: MachineRegistry.localID, key: routeTabID)) === expectedLink)
        #expect(diff.gitLink(for: routeTab) === expectedLink)

        // Sidebar-label-only match and ambiguous duplicate-host match both refuse (never local fallback).
        for (id, tab) in [(labelTabID, labelTab), (dupTabID, dupTab)] {
            #expect(services.agentTabs.remoteMachineID(of: id, machine: MachineRegistry.localID) == nil)
            #expect(services.agentTabs.gitLinkScoped?(AgentTabKey(machine: MachineRegistry.localID, key: id)) == nil)
            #expect(diff.gitLink(for: tab) == nil)
        }

        // Normal local chat stays local.
        #expect(services.agentTabs.remoteMachineID(of: localTabID, machine: MachineRegistry.localID) == nil)
        #expect(services.agentTabs.gitLinkScoped?(AgentTabKey(machine: MachineRegistry.localID, key: localTabID)) === services.agentGit.local)
        #expect(diff.gitLink(for: localTab) === services.agentGit.local)
    }

    @Test func remoteDiffOpenFileFailsClosedWhenRemoteDaemonIsUnavailable() throws {
        let fixture = try CloudFileRoutingTests.fixture(localPane: true)
        defer { fixture.close() }
        let services = fixture.services
        let remote = try #require(services.machines.ssh.first)
        let remoteLink = services.agentGit.link(for: remote.daemon)

        let localFile = fixture.root.appendingPathComponent("local-secret.txt")
        try Data("local\n".utf8).write(to: localFile)

        let diff = DiffPageService(services: services)
        let repo = DiffRepository(root: fixture.root.path, branch: nil, base: nil)
        // Open remote diff tab without pre-set machine, then remove remote machine so daemon lookup fails.
        let key = diff.open(repository: repo, gitLink: remoteLink, in: fixture.pane, focus: true, on: nil)
        // Before removing remote: makeView resolves machine from remoteLink so provider exposes openFile.
        _ = diff.makeView(for: key, in: fixture.controller)
        let provider = try #require(diff.provider(key))
        #expect(provider.machine == services.machines.machineName(remote.machineID))
        let config = provider.withOpenFile(["ops": .array([])])
        #expect(config["ops"]?.arrayValue?.contains(.string(DiffPageProvider.openFileOp)) == true)
        #expect(diff.route(for: key).flatMap(DiffTabRoute.init) == .machine(id: remote.machineID, root: fixture.root.path))

        // Once the remote machine is disconnected/removed, openFile must fail closed and never open locally.
        _ = services.machines.removeSSH(remote.machineID)
        #expect(diff.openFile(localFile, line: 1, target: .tab, from: key) == false)
        #expect(diff.openFile(localFile, line: 1, target: .editor, from: key) == false)
        #expect(diff.openFile(localFile, line: 1, target: .finder, from: key) == false)
    }
}
