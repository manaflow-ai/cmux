import AppKit
import CmuxNextActions
@testable import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDaemon
import CmuxNextTestSupport
import Foundation
import Testing

/// What a terminal tab that opens and closes costs the parked New Tab spare, in the app, by count
/// (`debug.new_tab state` gives the same numbers as `parked`). The spare is out of sight and the pane's size does not
/// change, so the answer is nothing: no layout of the parked page, no show or hide of it, no split render, in the
/// action's turn or after it, and the same after one earlier open or fifty.
///
/// Before, the pool fitted its parked page 120 ms after every pane layout change, which fitted a prefetching page
/// back and started its three split renders again (stall owner `NewTabSparePool.fit`: 132 ms of main thread per stall
/// with no tab opened by anyone, no-input control of 2026-12-08; the bench's load opens and closes a terminal tab
/// every 2 s).
@MainActor @Suite(.serialized, .timeLimit(.minutes(5)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"),
                  .closesItsWindows)
struct NewTabSpareParkedCostTests {
    @Test(arguments: [1, 50]) func aTerminalTabOpenedAndClosedCostsTheParkedSpareNothing(earlier: Int) async throws {
        try await PasswordManagerRouteTests.withApp { services, _ in
            services.agentTabs.localHost = AgentSessionRef.host(installID: "cn-spare-cost-\(earlier)")
            try #require(services.agentTabs.canHostChat, "this build has no New Tab page")
            let (window, pane) = try await NewTabOpenFramesTests.focusedPane(services)
            let folder = try NewTabRapidPairTests.folder()
            var rig: NewTabRapidPairTests.Rig?
            defer { NewTabRapidPairTests.cleanUp(services, rig, folder) }
            rig = try await NewTabRapidPairTests.filledPool(services, window: window, folder: folder)
            let pool = services.newTabSpares
            pool.parked.quiet = .milliseconds(60)
            let spare = try #require(pool.spare?.view)
            try await PasswordManagerRouteTests.until({ spare.frame.size == NewTabSparePool.newTabContentSize(in: pane) && !pool.parked.work.isPending },
                                                      report: { "the pool never came to rest: \(pool.parked.report())" })

            /// A terminal tab opens in the pane and closes again. No input event comes with it: for the pool it is a
            /// tab that anything but the person opened.
            @MainActor func openAndClose() async throws {
                let tabs = pane.orderedIDs.count
                #expect(services.registry.perform("newSurface", invocation: ActionInvocation(origin: .user)))
                try await PasswordManagerRouteTests.until({ pane.orderedIDs.count == tabs + 1 }, report: { "no tab opened: \(pane.orderedIDs)" })
                #expect(services.registry.perform("closeTab", invocation: ActionInvocation(origin: .user)))
                try await PasswordManagerRouteTests.until({ pane.orderedIDs.count == tabs }, report: { "the tab never closed: \(pane.orderedIDs)" })
            }
            for _ in 0..<earlier { try await openAndClose() }
            try await PasswordManagerRouteTests.until({ !pool.parked.work.isPending }, report: { "the pool never came to rest: \(pool.parked.report())" })

            let before = pool.parking.counts, turns = pool.parked.work.counts.turns, renders = pool.parked.report()["prefetch_renders"]
            try await openAndClose()
            #expect(pool.parking.counts == before, "the open and close laid the parked spare out before the app rested: \(pool.parking.counts) after \(before)")
            try await PasswordManagerRouteTests.until({ !pool.parked.work.isPending && pool.parked.work.counts.turns > turns },
                                                      report: { "no turn at rest followed the open and close: \(pool.parked.report())" })
            #expect(pool.parking.counts == before, "a tab open and close cost the parked spare \(pool.parking.counts) after \(before), \(earlier) earlier")
            #expect(pool.parked.report()["prefetch_renders"] == renders, "a tab open and close rendered split frames")
            #expect(pool.spare?.view === spare, "the pool no longer holds its spare")
        }
    }
}
