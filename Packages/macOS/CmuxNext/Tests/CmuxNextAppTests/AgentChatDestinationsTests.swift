import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextControl
import CmuxNextDaemon
@testable import CmuxNextPalette
import Foundation
import Testing

@MainActor @Suite
struct AgentChatDestinationsTests {
    static let sameNameCloudID = "312fc5c9-13bd-4e68-a663-ea9f0c730d21"

    @Test func aCloudDestinationUsesItsFocusedWorkspaceAndPane() throws {
        let services = MachineIconTests.services()
        let session = Self.focusedCloud(services)
        let destination = try #require(AgentChatPlacement.destination(on: session.daemon, services: services))
        #expect(destination.daemon === session.daemon)
        #expect(destination.workspace.id == "focused-project")
        #expect(destination.pane.handle == PaneID(rawValue: 22))
        #expect(destination.cwd(nil) == "/focused-project")
        #expect(destination.cwd("/explicit") == "/explicit")
    }

    final class EmptyTargets: PaletteTargetSource {
        func targets(of kind: ActionTargetKind) -> [PaletteTargetOption] { [] }
    }

    @Test func paletteLoadsTheSameRowsAndForwardsTheChosenHost() async throws {
        let registry = ActionRegistry.standard()
        var chosen: String?
        registry.bind("palette.newAgentChatOn", run: { chosen = $0["host"]?.targetValue?.id })
        let descriptor = try #require(ActionCatalog.all.first { $0.id == "palette.newAgentChatOn" })
        let source = Self.source.paletteTargets(next: EmptyTargets())
        let flow = PaletteArgumentFlow(registry: registry, descriptor: descriptor, targets: source)
        guard case .push(let page) = flow.effect(collected: ActionInvocation()) else { Issue.record("no chooser"); return }
        let provider = try #require(page.providers.first)
        #expect(provider.immediateItems?.first?.id == "option:local")
        #expect(provider.refreshesOnOpen)
        let items = await provider.items()
        // A redialing peer is neither greyed nor labelled (Leo, 2026-11-24: "the graying out of workspaces, nah").
        let redialing = try #require(items.first { $0.id == "option:build-box" })
        #expect(redialing.isEnabled)
        #expect(redialing.subtitle == nil)
        let peer = try #require(items.first { $0.id == "option:dev-box" })
        // A row's run is decided when it is picked (`.deferred`, #42286), as the palette does with `resolved()`.
        guard case .perform(let pick) = peer.primary.effect.resolved() else { Issue.record("no pick"); return }
        pick()
        #expect(chosen == "dev-box")
        let cloud = try #require(items.first { $0.id == "option:cloud-machine:" + Self.sameNameCloudID })
        #expect(cloud.isEnabled)
        #expect(items.contains { $0.id == "option:cloud-peer" })
        guard case .perform(let pickCloud) = cloud.primary.effect.resolved() else { Issue.record("no Cloud pick"); return }
        pickCloud()
        #expect(chosen == "cloud-machine:" + Self.sameNameCloudID, "the chooser forwards the stable Cloud ID, not its matching peer name")
        #expect(items.first { $0.id == "option:cloud-machine:vm-ready" }?.isEnabled == true)
        // Other machine actions still read their existing target source.
        #expect(source.targets(of: .machine, for: "workspace.newOnMachine").isEmpty)
    }

}

/// These run the real tab creation path against the same-tree daemon. The inventory is public
/// fixture data; no remote account or peer process is needed to check routing and refusals.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct AgentChatDestinationActionTests {
    /// Released on timeout and cleanup. A provider reached after
    /// cleanup returns immediately, so sequential inventory reads cannot suspend cleanup again.
    @MainActor private final class InventoryGate {
        private var released = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var calls = 0

        func wait() async {
            calls += 1
            guard !released else { return }
            await withCheckedContinuation { waiting.append($0) }
        }

        func release() {
            released = true
            let pending = waiting
            waiting.removeAll()
            for continuation in pending { continuation.resume() }
        }
    }

    @Test(arguments: [false, true])
    func cloudPlacementUsesWindowFocusBeforeDaemonRecency(away: Bool) async throws {
        try await AgentChatActionFixture.withApp { services, _ in
            let window = try #require(services.windows.active)
            let localWorkspace = window.state.workspaceID
            let session = AgentChatDestinationsTests.focusedCloud(services)
            window.state.machineID = session.machineID
            window.state.workspaceID = "focused-project"
            // A workspace switch updates this selection before the mounted content/focus
            // topology catches up. Its remembered pane must beat the old workspace's focus.
            #expect(window.state.focus.state.topology.workspace != "focused-project")
            window.state.focus.send(.restoredPane("pane:21", workspace: "focused-project"))
            if away {
                window.state.machineID = MachineRegistry.localID
                window.state.workspaceID = localWorkspace
            }
            let destination = try #require(AgentChatPlacement.destination(on: session.daemon, services: services))
            #expect(destination.workspace.id == "focused-project")
            #expect(destination.pane.handle == PaneID(rawValue: 21))
            #expect(destination.cwd(nil) == "/other")
        }
    }

    @Test(arguments: ["local", "This Mac", "dev-box"])
    func aLocalOrPeerDestinationWorksWhileARemoteDaemonIsActive(host: String) async throws {
        try await AgentChatActionFixture.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "destination-from-remote")
            try #require(services.agentTabs.canHostChat)
            let remote = MachineIconTests.cloudMachine(services, id: "vm-current-chat")
            services.routedDaemon = remote.daemon
            defer { services.routedDaemon = nil }
            #expect(!services.activeDaemon.isLocal)
            let before = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
            let cwd = host == "dev-box" ? "/tmp" : AgentChatActionFixture.localCwd
            let invocation = ActionInvocation(arguments: ["host": .string(host), "cwd": .string(cwd)], origin: .cli)
            let result = await AgentHandlers.createOnHost(host, invocation: invocation,
                destinations: AgentChatDestinationsTests.source, context: AppActionContext(services: services))
            let created = try await AgentChatActionFixture.created(in: services, after: before, fields: result.get())
            let view = try #require(services.agentTabs.view(for: created.id))
            let reply = await view.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
            let handshake = try #require(reply["value"] as? [String: Any], "\(reply)")
            #expect(handshake["cwd"] as? String == cwd)
            #expect(handshake["peer"] as? String == (host == "dev-box" ? host : nil))
            #expect(remote.daemon.store.workspaces.flatMap(\.screens).flatMap(\.panes).flatMap(\.tabs).isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func aLocalDestinationTitleCreatesALocalChat(targeted: Bool) async throws {
        try await AgentChatActionFixture.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "local-destination-fixture")
            try #require(services.agentTabs.canHostChat, "this build has no agent page")
            let pane = try #require(services.windows.active?.focusedPane)
            let before = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
            let source = AgentChatDestinationsTests.source
            let invocation = ActionInvocation(
                target: targeted ? ActionTargetRef(kind: .pane, id: pane.paneKey) : nil,
                arguments: ["host": .string(source.local.title), "cwd": .string(AgentChatActionFixture.localCwd)], origin: .cli)
            let result = await AgentHandlers.createOnHost(source.local.title, invocation: invocation,
                destinations: source, context: AppActionContext(services: services))
            let created = try await AgentChatActionFixture.created(in: services, after: before, fields: result.get())
            let view = try #require(services.agentTabs.view(for: created.id))
            let reply = await view.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
            let handshake = try #require(reply["value"] as? [String: Any], "\(reply)")
            #expect(handshake["cwd"] as? String == AgentChatActionFixture.localCwd)
            #expect(handshake["peer"] == nil, "a resolved local title is not an acpmux peer")
            #expect(!view.model.remoteChat)
        }
    }

    @Test(arguments: [false, true], [ActionOrigin.cli, .mcp])
    func peerCreationKeepsTheRequestedFolderAndPicks(targeted: Bool, origin: ActionOrigin) async throws {
        try await AgentChatActionFixture.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "destination-action-fixture")
            try #require(services.agentTabs.canHostChat, "this build has no agent page")
            let pane = try #require(services.windows.active?.focusedPane)
            let expectedWorkspace = try #require(pane.workspace?.workspace.id)
            let before = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
            let invocation = ActionInvocation(
                target: targeted ? ActionTargetRef(kind: .pane, id: pane.paneKey) : nil,
                arguments: ["host": .string("dev-box"), "cwd": .string("/tmp"),
                            "harness": .string("fake"), "model": .string("fixture-model")], origin: origin)
            let result = await AgentHandlers.createOnHost("dev-box", invocation: invocation,
                destinations: AgentChatDestinationsTests.source, context: AppActionContext(services: services))
            let created = try await AgentChatActionFixture.created(in: services, after: before, fields: result.get())
            if targeted {
                #expect(pane.pane.tabs.contains { $0.id == created.id }, "the peer chat keeps the requested local pane")
            } else {
                // Without a pane target the existing chat-dock placement may move the tab.
                let actualWorkspace = try #require(services.agentTabs.workspace(holding: created.id)?.id)
                #expect(actualWorkspace == expectedWorkspace)
            }
            let view = try #require(services.agentTabs.view(for: created.id))
            let reply = await view.model.respond(to: AgentPaneRequest(body: ["method": "ready"]))
            let handshake = try #require(reply["value"] as? [String: Any], "\(reply)")
            #expect(handshake["cwd"] as? String == "/tmp", "the created chat's actual folder")
            #expect(view.model.handshakeCwd == "/tmp")
            #expect(handshake["peer"] as? String == "dev-box")
            #expect(handshake["harness"] as? String == "fake")
            #expect(handshake["model"] as? String == "fixture-model")
            #expect(view.model.remoteChat)
        }
    }

    @Test(arguments: ["missing", "build-box", "cloud-machine:vm-paused", "cloud-machine:vm-ready"])
    func unavailableDestinationsNeverCreateALocalFallback(host: String) async throws {
        try await AgentChatActionFixture.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "destination-refusal-fixture")
            let before = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
            let invocation = ActionInvocation(arguments: ["host": .string(host), "cwd": .string("/tmp")], origin: .cli)
            let result = await AgentHandlers.createOnHost(host, invocation: invocation,
                destinations: AgentChatDestinationsTests.source, context: AppActionContext(services: services))
            guard case .failure(let failure) = result else { Issue.record("unavailable destination created a chat"); return }
            if host == "missing" { #expect(failure.refusal == .notFound) }
            else { #expect(!failure.message.isEmpty) }
            // A stale ready Cloud row must revalidate the actual signed-in account and live
            // machine before creating anything. The fixture app has neither.
            #expect(Set(PasswordManagerRouteTests.tabs(services).map(\.id)) == before)
        }
    }

    @Test func theBoundPaletteChooserCreatesAChatThroughTheCanonicalAction() async throws {
        try await AgentChatActionFixture.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "palette-destination-fixture")
            try #require(services.agentTabs.canHostChat, "this build has no agent page")
            let before = Set(PasswordManagerRouteTests.tabs(services).map(\.id))
            // No test binding: this must be the handler installed by AppActions.bind.
            let run = RegistryControlBridge(registry: services.registry).performActionTracked(
                ControlActionRequest(actionID: "palette.newAgentChatOn",
                                     arguments: ["host": .string("local")], origin: ActionOrigin.cli.rawValue))
            let fields = try await AgentChatActionFixture.finish(run)
            let created = try await AgentChatActionFixture.created(in: services, after: before, fields: fields)
            #expect(created.agentSession != nil)
        }
    }
}
