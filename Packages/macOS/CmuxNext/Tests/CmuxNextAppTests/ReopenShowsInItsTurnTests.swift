import AppKit
import CmuxNextActions
@testable import CmuxNextApp
@testable import CmuxNextDaemon
import Foundation
import Testing

/// Reopen Closed Tab (Shift-Cmd-T) shows its tab in the key's own turn (tab-close/reopen-in-turn).
///
/// 2026-12-08, frame-rules' film of the key on the base and on cut 3's twin: about 40 refreshes of wrong pictures
/// in the strip, the address row and the page, 25 to 30 more moved, and the key waited for the daemon's reply. In
/// the key's turn nothing changed: the tab arrived a round trip later, selected a step after that.
///
/// Want, the close's mirror: when the key's handler returns, the pane's strip lists the reopened tab at its old
/// slot, selected, with the title it closed with, and every other tab where it was. Then the daemon's tab takes
/// that cell: the strip ends as it was before the close, the reopened tab selected.
///
/// The app against the same-tree daemon, the key as the registry runs it for a person (`origin: .user`). The
/// checks of the key's turn run with no wait between the key and them. Not asked here: what the pane draws under
/// the tab's row, and whether any frame between the key and the daemon's tab showed another strip (no frame runs
/// in this harness: the film asks that).
@MainActor @Suite(.serialized, .timeLimit(.minutes(3)), .enabled(if: SameTreeDaemonBinary.url != nil, "needs the same-tree cmux-tui"))
struct ReopenShowsInItsTurnTests {
    @Test func theKeysTurnEndsWithTheClosedTerminalTabInItsSlotSelected() async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let pane = try #require(services.windows.active?.focusedPane, "setup: no focused pane")
            let model = pane.pane
            // Three terminal tabs after the pane's own: the one closed has a tab on each side.
            var made: [SurfaceID] = []
            for _ in 0..<3 {
                let created = try await connection.newTab(in: model.handle, options: SpawnOptions())
                made.append(created.surface)
            }
            try await PinnedPageTests.until({ made.allSatisfy { store.tab(surface: $0)?.terminalID != nil } }, report: { "setup: the new tabs are not listed" })
            pane.syncStripFromStore()
            let closedID = try #require(store.tab(surface: made[1])?.id, "setup: no tab to close")
            let before = pane.orderedIDs.map(\.rawValue)
            let slot = try #require(before.firstIndex(of: closedID), "setup: the strip does not list the tab to close: \(before)")
            try #require(slot > 0 && slot < before.count - 1, "setup: the tab to close has no tab on each side: \(before)")
            let title = try #require(pane.stripModel.orderedTabs.first { $0.id.rawValue == closedID }?.title, "setup: the tab to close has no cell")
            let kept = before.filter { $0 != closedID }, seen = Set(store.closedItems.map(\.id))

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: closedID), origin: .cli)))
            let coordinator = services.machines.reopenCoordinator
            try await PinnedPageTests.until({
                store.tab(surface: made[1]) == nil && store.closedItems.contains { !seen.contains($0.id) }
                    && !coordinator.shouldQueueReopen && pane.orderedIDs.map(\.rawValue) == kept
            }, report: { "setup: the close did not settle: strip \(pane.orderedIDs.map(\.rawValue)), want \(kept); closed items \(store.closedItems.count)" })

            // The key. No wait between it and the checks of its turn.
            #expect(services.registry.perform("reopenClosedBrowserPanel", invocation: ActionInvocation(origin: .user)), "the key did not run")
            let strip = pane.orderedIDs.map(\.rawValue)
            #expect(strip.count == before.count, "the key's turn ends with the strip \(strip): the reopened tab is not in it (before the close: \(before))")
            let shown = strip.indices.contains(slot) ? strip[slot] : "none"
            #expect(strip.filter { $0 != shown } == kept, "the key's turn ends with the strip \(strip): want the tabs \(kept) around a new tab at slot \(slot)")
            let selected = pane.stripModel.selectedID?.rawValue ?? "none"
            #expect(selected == shown && strip.count == before.count, "the key's turn ends with \(selected) selected: want the reopened tab at slot \(slot) of \(strip)")
            let shownTitle = pane.stripModel.orderedTabs.first { $0.id.rawValue == shown }?.title ?? "none"
            #expect(shownTitle == title && strip.count == before.count, "the tab at slot \(slot) is titled \(shownTitle): want \(title), the title the tab closed with")

            // The daemon's tab takes the cell: the strip is as before the close, the reopened tab selected.
            try await PinnedPageTests.until({ store.tab(idOrResource: closedID).map { !ProvisionalTab.isProvisional(surface: $0.surface) } == true },
                                            report: { "the daemon's reopened tab is not listed under its id \(closedID): strip \(pane.orderedIDs.map(\.rawValue))" })
            try await PinnedPageTests.until({ pane.orderedIDs.map(\.rawValue) == before && pane.stripModel.selectedID?.rawValue == closedID },
                                            report: { "the strip ends as \(pane.orderedIDs.map(\.rawValue)), selected \(pane.stripModel.selectedID?.rawValue ?? "none"): want \(before) with \(closedID) selected" })
        }
    }
}
