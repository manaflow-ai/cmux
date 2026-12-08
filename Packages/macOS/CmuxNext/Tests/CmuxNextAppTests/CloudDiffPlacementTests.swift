import AppKit
import CmuxNextActions
import CmuxNextBridge
import CmuxNextDaemonService
import CmuxNextDiff
import CmuxNextLayout
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextDaemon

@MainActor @Suite(.serialized, .timeLimit(.minutes(2)))
struct CloudDiffPlacementTests {

    @Test func unavailableRepositoryDoesNotLeaveABesidePlacementWaiter() async throws {
        let fixture = try await PalettePickerSourcesTests.fixture()
        defer { fixture.close() }
        let services = fixture.services
        let pane = try #require(fixture.controller.focusedPane)
        ViewerHandlers.bind(into: services.registry, context: AppActionContext(services: services))
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .pane, id: pane.paneKey),
                                          arguments: ["path": .string("/missing-repository")], origin: .cli)
        invocation.besideCaller = true
        invocation.newColumnBeside = true
        let start = ContinuousClock.now
        let work = services.registry.capturingWork { #expect(services.registry.perform("openDiffViewer", invocation: invocation)) }
        var failures: [ActionWorkFailure] = []
        for task in work { if let failure = await task.value { failures.append(failure) } }
        #expect(start.duration(to: .now) < .seconds(5), "repository refusal waited for an impossible tab")
        #expect(!failures.contains { $0.message.contains("new tab did not open") })
    }
    @Test(arguments: [false, true])
    func failedBesideOpenCompletesWithoutAWait(_ newColumn: Bool) async throws {
        let fixture = try await PalettePickerSourcesTests.fixture()
        defer { fixture.close() }
        let services = fixture.services
        let pane = try #require(fixture.controller.focusedPane)
        var invocation = ActionInvocation(origin: .cli)
        invocation.besideCaller = true
        invocation.newColumnBeside = newColumn
        var opening: AgentBesidePlacement.Opening?
        let work = services.registry.capturingWork { opening = AgentBesidePlacement.opening(invocation, in: pane, then: nil) }
        opening?.failed("expected creation failure")
        // A late success after failure cannot select or move a tab.
        opening?.created(1)
        for task in work { #expect(await task.value?.message == "expected creation failure") }
        #expect(pane.pendingSelect.surface == nil)
    }

    @Test func unsupportedBesideDiffRefusesWithoutAnAppOnlyFallback() async throws {
        let fixture = try await PalettePickerSourcesTests.fixture()
        defer { fixture.close() }
        let services = fixture.services
        let pane = try #require(fixture.controller.focusedPane)
        var invocation = ActionInvocation(origin: .cli)
        invocation.besideCaller = true
        invocation.newColumnBeside = true
        let work = services.registry.capturingWork {
            let opening = AgentBesidePlacement.opening(invocation, in: pane, then: nil)
            let key = services.viewers.diffPages.open(repository: DiffRepository(root: "/missing", branch: nil, base: nil),
                in: pane, focus: false, created: opening.created,
                failed: { opening.failed($0.map { ActionWorkFailure("open diff", $0) }) })
            #expect(!services.pages.tabIDs(in: pane.paneKey).contains(key))
        }
        for task in work { #expect(await task.value?.message.contains("page-tabs-v1") == true) }
    }

    @Test func legacyExistingColumnPlacementDoesNotAddAnUnfinishableWaiter() async throws {
        let fixture = try await PalettePickerSourcesTests.fixture()
        defer { fixture.close() }
        let pane = try #require(fixture.controller.focusedPane)
        var invocation = ActionInvocation(origin: .cli)
        invocation.besideCaller = true
        let work = fixture.services.registry.capturingWork {
            _ = AgentBesidePlacement.placed(invocation, in: pane, then: nil)
        }
        #expect(work.isEmpty, "legacy callers cannot finish a failure-aware waiter")
    }

    @Test func nativeChangesReportsAnOfflineMachineWithoutCapturedWork() async throws {
        let fixture = try CloudFileRoutingTests.fixture()
        defer { fixture.close() }
        let services = fixture.services
        var notices: [String] = []
        services.registry.remoteFailureObserver = { _, message in notices.append(message) }
        var invocation = ActionInvocation(target: ActionTargetRef(kind: .pane, id: fixture.pane.paneKey),
            arguments: ["path": .string("/home/cmux/project")], origin: .user)
        invocation.besideCaller = true
        invocation.besideTakesFocus = true
        invocation.newColumnBeside = true
        #expect(services.registry.perform("openDiffViewer", invocation: invocation))
        try await PasswordManagerRouteTests.until({ !notices.isEmpty })
        #expect(notices.count == 1)
        #expect(notices.first?.contains("Move VM") == true)
        #expect(!notices.contains { $0.contains("new tab did not open") })
    }

    @Test func nativeCreationFailureReportsOnceAndDoesNotLeaveAHiddenDiff() async throws {
        let fixture = try CloudFileRoutingTests.fixture()
        defer { fixture.close() }
        let services = fixture.services
        let daemon = fixture.pane.daemon
        let identity = DaemonIdentity(capabilities: ["page-tabs-v1", "page-tab-route-v1"], generation: "cloud-diff-placement")
        daemon.store.noteHandshake(identity)
        daemon.store.connectionState = .connected(identity)
        services.pages.createStoreTab = { _, _, _, _, _, _ in throw DaemonError.notConnected }
        var notices: [String] = []
        services.registry.remoteFailureObserver = { _, message in notices.append(message) }
        var invocation = ActionInvocation(origin: .user)
        invocation.besideCaller = true
        invocation.newColumnBeside = true
        let opening = AgentBesidePlacement.opening(invocation, in: fixture.pane, then: nil)
        let key = services.viewers.diffPages.open(repository: DiffRepository(root: "/home/cmux/project", branch: nil, base: nil),
            gitLink: services.agentGit.link(for: daemon), in: fixture.pane, focus: false, on: daemon,
            created: opening.created, failed: { opening.failed($0.map { ActionWorkFailure("open diff", $0) }) })
        try await PasswordManagerRouteTests.until({ !notices.isEmpty })
        #expect(notices.count == 1)
        #expect(!services.pages.tabIDs(in: fixture.pane.paneKey).contains(key))
        #expect(fixture.pane.pane.tabs.count == 1)
    }


}
