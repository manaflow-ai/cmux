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
