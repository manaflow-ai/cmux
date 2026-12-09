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

    /// One tab as the strip lists it: its id and its group.
    private struct Listed: Equatable, CustomStringConvertible {
        let id: String, group: String?
        var description: String { group.map { "\(id):\($0)" } ?? id }
    }

    /// A tab of a group comes back in its group. 2026-12-08, the film of the key on a group's first tab: the tab's
    /// stand-in stood before the group's chip for 2 refreshes, then tab and chip crossed for about 5. The strip puts
    /// a group's chip before the group's first member; the stand-in was a tab of no group, and the daemon lists a
    /// reopened tab with no group too before it puts the tab back.
    ///
    /// Want: when the key's handler returns, the strip lists the reopened tab at its old slot in its group, every
    /// other tab as it was; and whenever the strip lists it from then until the daemon's records say the group, it
    /// is at that slot and in that group. `member`: which of the group's three tabs closes (first, middle, last).
    ///
    /// The time after the key's turn is sampled about once a millisecond: a strip listed for less than that
    /// between two samples is not seen (no frame runs in this harness: the film asks that).
    @Test(arguments: [0, 1, 2])
    func aGroupsTabComesBackInItsGroupFromTheKeysTurn(_ member: Int) async throws {
        try await PinnedPageTests.withApp { services, connection in
            let store = services.daemon.store
            let pane = try #require(services.windows.active?.focusedPane, "setup: no focused pane")
            let model = pane.pane
            // The pane's own tab, then three terminal tabs in one group.
            var made: [SurfaceID] = []
            for _ in 0..<3 {
                let created = try await connection.newTab(in: model.handle, options: SpawnOptions())
                made.append(created.surface)
            }
            try await PinnedPageTests.until({ made.allSatisfy { store.tab(surface: $0)?.terminalID != nil } }, report: { "setup: the new tabs are not listed" })
            let group = try #require(try await connection.createTabGroup(tabs: made).groupID, "setup: the daemon made no group")
            try await PinnedPageTests.until({ made.allSatisfy { store.tab(surface: $0)?.tabGroup == group } }, report: { "setup: the three tabs are not in one group" })
            // The strip follows the store a step later (each tab's item is mapped again in its own step), so the set-up
            // waits for the strip itself: read in the store's turn, it listed the three tabs with no group.
            let listed = { pane.stripModel.orderedTabs.map { Listed(id: $0.id.rawValue, group: $0.groupID?.rawValue) } }
            try await PinnedPageTests.until({ listed().filter { $0.group == group.rawValue }.count == 3 },
                                            report: { "setup: the strip does not list the three tabs in one group: \(listed())" })
            let before = listed()
            let closedID = try #require(store.tab(surface: made[member])?.id, "setup: no tab to close")
            // No closure inside a `#require` here: one there and the next closure of the same type after it were compiled as one function.
            let kept = before.filter { $0.id != closedID }, seen = Set(store.closedItems.map(\.id))
            let at = before.map(\.id).firstIndex(of: closedID), members = before.map(\.group).filter { $0 == group.rawValue }.count
            let slot = try #require(at, "setup: the strip does not list the tab to close: \(before)")
            try #require(members == 3 && slot > 0, "setup: the strip does not list the three tabs in the group after another tab: \(before)")

            #expect(services.registry.perform("closeTab", invocation: ActionInvocation(target: ActionTargetRef(kind: .tab, id: closedID), origin: .cli)))
            let coordinator = services.machines.reopenCoordinator
            try await PinnedPageTests.until({
                store.tab(surface: made[member]) == nil && store.closedItems.contains { !seen.contains($0.id) }
                    && !coordinator.shouldQueueReopen && listed() == kept
            }, report: { "setup: the close did not settle: strip \(listed()), want \(kept); closed items \(store.closedItems.count)" })

            // What is wrong with the reopened tab as the strip lists it now: nil when it is at its old slot, in its
            // group, among the tabs that stayed. `listedOnce`: a strip that does not list exactly one tab beside
            // those that stayed is wrong too (the key's turn); else it says nothing of the reopened tab.
            let fault = { (listedOnce: Bool) -> String? in
                let strip = listed(), stayed = Set(kept.map(\.id))
                let back = strip.indices.filter { !stayed.contains(strip[$0].id) }
                guard back.count == 1, let index = back.first else { return listedOnce ? "the strip lists \(strip): want one tab beside \(kept)" : nil }
                if strip.filter({ stayed.contains($0.id) }) != kept { return "the strip lists \(strip): the tabs that stayed are not as they were (\(kept))" }
                if index != slot { return "the strip lists \(strip): the reopened tab is at slot \(index), want \(slot)" }
                return strip[index].group == group.rawValue ? nil : "the strip lists \(strip): the reopened tab at slot \(slot) is not in its group \(group.rawValue)"
            }

            // The key. No wait between it and the check of its turn.
            #expect(services.registry.perform("reopenClosedBrowserPanel", invocation: ActionInvocation(origin: .user)), "the key did not run")
            let inTurn = fault(true)
            #expect(inTurn == nil, "the key's turn ends wrong: \(inTurn ?? "")")

            // From the key's turn until the daemon's records say the group: the same slot, the same group.
            let landed = { store.tab(idOrResource: closedID).map { !ProvisionalTab.isProvisional(surface: $0.surface) && $0.tabGroup == group } == true }
            let clock = ContinuousClock(), limit = clock.now.advanced(by: .seconds(20))
            var faults: [String] = [], samples = 0
            while !(landed() && listed() == before) {
                try #require(clock.now < limit, "the strip did not end as before the close: \(listed()), want \(before); the daemon's tab is listed in its group: \(landed())")
                samples += 1
                if let wrong = fault(false), faults.last != wrong { faults.append(wrong) }
                try await Task.sleep(for: .milliseconds(1))
            }
            #expect(faults.isEmpty, "between the key's turn and the daemon's group the reopened tab left its slot or its group (\(samples) samples):\n\(faults.joined(separator: "\n"))")
            try await PinnedPageTests.until({ pane.stripModel.selectedID?.rawValue == closedID },
                                            report: { "the strip ends with \(pane.stripModel.selectedID?.rawValue ?? "none") selected: want the reopened tab \(closedID)" })
        }
    }
}
