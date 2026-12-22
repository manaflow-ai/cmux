import AppKit
import CmuxNextAgentActivity
import CmuxNextAgentPane
import CmuxNextDaemonService
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDaemon

/// A peer chat mirrored into a local workspace resolves its remote machine and git/diff link
/// through `MachineRegistry.machineID(peer:)` when a matching SSH/Cloud machine exists, and
/// refuses (never falling back to this Mac's local checkout) when no matching machine is registered.
@MainActor
@Suite(.serialized)
struct PeerChatRemoteResolutionTests {
    init() { _ = NSApplication.shared }

    @Test func localWorkspacePeerChatResolvesRemoteMachineAndGitLinkViaPeerFallback() throws {
        let services = AppServices(environment: AppEnvironment.current([:]))
        services.agentTabs.localHost = "install:this-mac"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("peer-res-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let remote = try CloudFileRoutingTests.remoteMachine(services, root: root)
        services.machines.add(remote)

        let peerTabID = "peer-chat-tab"
        let peerSession = "peer-sess-\(UUID().uuidString)"
        let unknownTabID = "unknown-peer-tab"
        let unknownSession = "unknown-peer-sess-\(UUID().uuidString)"
        let localTabID = "local-chat-tab"
        let localSession = "local-sess-\(UUID().uuidString)"

        var peerTab = TabSnapshot(surface: SurfaceID(rawValue: 10), tabResourceID: ResourceID(rawValue: peerTabID),
                                  kind: .conversation, title: "Peer Chat")
        peerTab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: peerSession))

        var unknownTab = TabSnapshot(surface: SurfaceID(rawValue: 11), tabResourceID: ResourceID(rawValue: unknownTabID),
                                     kind: .conversation, title: "Unknown Peer Chat")
        unknownTab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: unknownSession))

        var localTab = TabSnapshot(surface: SurfaceID(rawValue: 12), tabResourceID: ResourceID(rawValue: localTabID),
                                   kind: .conversation, title: "Local Chat")
        localTab.conversation = ConversationTabRef(agentSession: AgentSessionRef(host: "install:this-mac", session: localSession))

        let pane = PaneSnapshot(id: PaneID(rawValue: 1), tabs: [peerTab, unknownTab, localTab])
        let screen = ScreenSnapshot(id: ScreenID(rawValue: 1), layout: .leaf(pane.id), panes: [pane])
        let workspace = WorkspaceSnapshot(id: 1, key: nil, name: "local", screens: [screen])
        services.daemon.store.apply(snapshot: DaemonTree(workspaces: [workspace]))

        services.agentLanes.lanes[peerSession] = AgentActivityLane(
            id: peerSession, name: "Move VM/work", title: "work", peer: "Move VM",
            parent: nil, state: .idle, since: nil, error: nil
        )
        services.agentLanes.lanes[unknownSession] = AgentActivityLane(
            id: unknownSession, name: "unregistered-vm/work", title: "work", peer: "unregistered-vm",
            parent: nil, state: .idle, since: nil, error: nil
        )
        services.agentLanes.lanes[localSession] = AgentActivityLane(
            id: localSession, name: "local-work", title: "work", peer: nil,
            parent: nil, state: .idle, since: nil, error: nil
        )
        defer {
            services.agentLanes.lanes[peerSession] = nil
            services.agentLanes.lanes[unknownSession] = nil
            services.agentLanes.lanes[localSession] = nil
        }

        let diff = DiffPageService(services: services)
        let resolvedPeerTab = try #require(services.daemon.store.tab(idOrResource: peerTabID))
        let resolvedUnknownTab = try #require(services.daemon.store.tab(idOrResource: unknownTabID))
        let resolvedLocalTab = try #require(services.daemon.store.tab(idOrResource: localTabID))

        // Matching peer resolves to the registered SSH machine's ID and remote AgentPaneGitLink.
        #expect(services.agentTabs.remoteMachineID(of: peerTabID, machine: MachineRegistry.localID) == remote.machineID)
        let expectedLink = services.agentGit.link(for: remote.daemon)
        #expect(services.agentTabs.gitLinkScoped?(AgentTabKey(machine: MachineRegistry.localID, key: peerTabID)) === expectedLink)
        #expect(diff.gitLink(for: resolvedPeerTab) === expectedLink)

        // Peer with no registered SSH/Cloud machine returns nil (never local fallback).
        #expect(services.agentTabs.remoteMachineID(of: unknownTabID, machine: MachineRegistry.localID) == nil)
        #expect(services.agentTabs.gitLinkScoped?(AgentTabKey(machine: MachineRegistry.localID, key: unknownTabID)) == nil)
        #expect(diff.gitLink(for: resolvedUnknownTab) == nil)

        // Normal local chat stays local.
        #expect(services.agentTabs.remoteMachineID(of: localTabID, machine: MachineRegistry.localID) == nil)
        #expect(services.agentTabs.gitLinkScoped?(AgentTabKey(machine: MachineRegistry.localID, key: localTabID)) === services.agentGit.local)
        #expect(diff.gitLink(for: resolvedLocalTab) === services.agentGit.local)
    }
}
