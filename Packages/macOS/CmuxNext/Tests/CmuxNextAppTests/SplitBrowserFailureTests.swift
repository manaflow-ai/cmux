import AppKit
import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDaemon
import Foundation
import Testing

/// Split Browser Right/Down whose browser tab cannot open gives its caller the failure (review 2 of
/// pl-instant-swift, 920125e5024 had no runtime test): the open goes through the browser service's `create`
/// seam, which this test makes fail, against a same-tree cmux-tui.
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct SplitBrowserFailureTests {
    private struct Refused: Error, CustomStringConvertible {
        var description: String { "the test refused the browser tab" }
    }

    @Test(arguments: ["splitBrowserRight", "splitBrowserDown"])
    func aFailedOpenGivesTheCallerTheFailure(action: String) async throws {
        try await PinnedPageTests.withApp { services, _ in
            let browserTabs = services.cache.browserTabs
            browserTabs.create = { _, _, _, _, _, _, _, _ in throw Refused() }
            let model = try #require(services.daemon.store.workspaces.first?.screens.first?.panes.first)
            let panes = services.daemon.store.workspaces.first?.screens.first?.panes.count ?? 0
            let invocation = ActionInvocation(target: ActionTargetRef(kind: .pane, id: model.id), origin: .cli)
            var work: [ActionWork] = []
            let refusal = services.registry.capturingRefusal {
                work = services.registry.capturingWork {
                    _ = services.registry.perform(ActionID(rawValue: action), invocation: invocation)
                }
            }
            #expect(refusal == nil, "the split was refused before the open: \(refusal ?? "")")
            try #require(!work.isEmpty, "the action reported no work to its caller")
            var failures: [String] = []
            for task in work { if let failure = await task.value { failures.append(failure.message) } }
            let text = failures.joined(separator: " | ")
            #expect(text.contains("split-browser") || text.contains("new-frontend-browser-tab"), "no failure for the failed open: \(text)")
            #expect(text.contains("the test refused the browser tab"), "the open's reason is not in the failure: \(text)")
            #expect(services.daemon.store.workspaces.first?.screens.first?.panes.count == panes, "a split appeared without its tab")
        }
    }

    /// A person's browser tab that cannot open says so where refusals show, once, in the person's words: it was only
    /// logged, so Open as Page and a new tab just did nothing. `placed`: the open whose caller moves the tab (no
    /// stand-in); else the stand-in shows and goes again.
    @Test(arguments: [false, true])
    func aPersonsFailedOpenShowsARefusal(placed: Bool) async throws {
        try await PinnedPageTests.withApp { services, _ in
            try await Self.expectOneRefusal(placed: placed, services: services)
        }
    }

    private static func expectOneRefusal(placed: Bool, services: AppServices) async throws {
        services.cache.browserTabs.create = { _, _, _, _, _, _, _, _ in throw Refused() }
        let model: PaneModel = try #require(services.daemon.store.workspaces.first?.screens.first?.panes.first)
        let controller: PaneController = try #require(services.paneController(for: model))
        let tabs: Int = model.tabs.count
        var shown: [String] = []
        services.registry.refusalObserver = { (reason: String, quiet: Bool) in
            if !quiet { shown.append(reason) }
        }
        var made = false
        var then: (@MainActor (SurfaceID) -> Void)?
        if placed { then = { (_: SurfaceID) in made = true } }
        let blank = URL(string: "about:blank")
        let asked: Bool = controller.newBrowserTab(url: blank, engine: "webkit", background: placed, placementOwner: placed, then: then)
        #expect(asked)
        try await PasswordManagerRouteTests.until({ !shown.isEmpty }, report: { "the failed open showed nothing" })
        #expect(shown.count == 1, "the failure shows more than once: \(shown)")
        let text: String = shown.joined(separator: " | ")
        #expect(!text.contains("new-frontend-browser-tab"), "daemon text reached the person: \(text)")
        #expect(!text.contains("the test refused"), "daemon text reached the person: \(text)")
        #expect(!made, "a refused open told its caller it has a tab")
        #expect(model.tabs.count == tabs, "a refused open left its tab")
    }

    /// Leo 2026-11-03: "it's so slow to open and close ... we nede to be at least as fast". Split Browser
    /// Right made its tab in the source pane and then moved it (`daemonEcho`: nothing showed until two daemon
    /// replies). Where the daemon serves `frontend-browser-tab-split-v1`, the split and its browser stand-in
    /// show in the key's turn and one `new-frontend-browser-tab {split}` makes the tab in the new pane.
    @Test func theSplitShowsInTheKeysTurnAndOneCreateMakesItsTab() async throws {
        try await PinnedPageTests.withApp { services, _ in
            let store = services.daemon.store
            try #require(services.daemon.supports(DaemonCapability.frontendBrowserTabSplit.rawValue), "the same-tree daemon serves no split create")
            var splits: [ConversationTabSplit?] = []
            services.cache.browserTabs.create = { _, _, _, _, _, _, _, split in
                splits.append(split)
                throw Refused()
            }
            let model = try #require(store.workspaces.first?.screens.first?.panes.first)
            let panes = store.workspaces.first?.screens.first?.panes.count ?? 0
            let invocation = ActionInvocation(target: ActionTargetRef(kind: .pane, id: model.id), origin: .user)
            let work = services.registry.capturingWork {
                _ = services.registry.perform(ActionID(rawValue: "splitBrowserRight"), invocation: invocation)
            }
            #expect(store.workspaces.first?.screens.first?.panes.count == panes + 1, "the split did not show in the key's turn")
            #expect(store.pendingIntents.contains { intent in
                if case .splitPane(_, .right, _, let provisional) = intent { provisional.tab?.kind == .browser } else { false }
            }, "the new split holds no browser stand-in")
            for task in work { _ = await task.value }
            #expect(splits.count == 1, "one create, not a create and a move")
            #expect(splits.first??.direction == .right)
            #expect(store.workspaces.first?.screens.first?.panes.count == panes, "a refused create left its split")
        }
    }
}
