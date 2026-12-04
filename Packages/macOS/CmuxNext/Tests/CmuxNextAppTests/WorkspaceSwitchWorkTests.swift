import AppKit
@testable import CmuxNextApp
import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
import CmuxNextSidebar
import Foundation
import Testing

/// A WORKSPACE SWITCH COSTS WHAT THE TWO WORKSPACES SHOW (2026-12-04: the same switch between the same two warm
/// workspaces took twice as long in a session of 1,278 workspaces as with the two alone). A switch between two warm
/// workspaces (both shown once, both kept mounted by the window) runs through the sidebar's real entry point in two
/// whole windows that differ only in the size of the rest of the session (``ActionWakesSession``). For one switch away
/// and back this suite counts the observation wakes, the tab item maps and strip maps of the acted workspace's panes,
/// the window title sets and the window moves of a page that the surface ledger never displaces; and the tab item
/// maps of the parked workspace while one of its tab titles changes, and of the switch back after that change.
///
/// - The counts are equal in both sessions.
/// - A switch back maps no tab item that did not change while parked (a parked strip keeps its items and their armed
///   observations, `ObservedItems.suspend`): before, each switch back mapped every tab of every pane again.
/// - A parked workspace maps no tab item when a tab title changes in it; the switch back maps that one tab only.
/// - The window title is set once per switch; the page never leaves the window; each pane shows the same tab after.
@MainActor @Suite(.serialized)
struct WorkspaceSwitchWorkTests {
    nonisolated static let small = 200
    nonisolated static let large = 1_200

    /// A page whose one view counts its window moves: a hidden workspace keeps its views in the window.
    final class Page: InternalPageProvider {
        let page = InternalPageID(rawValue: "switch-work-test")
        let view = MoveCounter()
        var title: String { "Notes" }
        var symbol: String { "doc" }
        func makeView(for key: String, in window: WindowController?) -> NSView { view }
    }

    final class MoveCounter: NSView {
        private(set) var moves = 0
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            moves += 1
        }
    }

    final class Count { var value = 0 }

    /// One switch away and back between two warm workspaces, and one tab title change while the acted one is parked.
    struct Round: Equatable, CustomStringConvertible {
        var wakes = 0
        var tabItemMaps = 0
        var stripMaps = 0
        var titleSets = 0
        var pageMoves = 0
        var sameSelection = false
        var parkedMaps = 0
        var mapsAfterChange = 0

        var description: String {
            "wakes \(wakes), tab item maps \(tabItemMaps), strip maps \(stripMaps), title sets \(titleSets), page moves \(pageMoves), "
                + "same selection \(sameSelection), parked maps \(parkedMaps), maps after the change \(mapsAfterChange)"
        }
    }

    private static var measured: [Int: Round] = [:]

    static func round(others: Int) async throws -> Round {
        if let round = measured[others] { return round }
        let round = try await ActionWakesSession.open(others: others) { try await measure($0) }
        measured[others] = round
        print("WorkspaceSwitchWork \(others): \(round)")
        return round
    }

    private static func measure(_ session: ActionWakesSession) async throws -> Round {
        let (services, controller, store) = (session.services, session.controller, session.store)
        let provider = Page()
        services.pages.register(provider)
        let shown = try session.pane(ActionWakesSession.p2)
        let page = services.pages.open(provider.page, in: shown.paneKey, of: store)
        shown.syncStripFromStore()
        shown.applySelection(StripTabID(page))
        shown.showSelected()
        await session.settle()
        try #require(shown.currentTabKey == page && provider.view.window != nil, "fixture: the page does not show in pane 12")
        let otherKey = ActionWakesSession.key(2)
        let away = { SidebarNavigation.activate(.workspace(CmuxNextSidebar.WorkspaceID(otherKey)), in: controller, services) }
        let back = { SidebarNavigation.activate(.workspace(CmuxNextSidebar.WorkspaceID(ActionWakesSession.actedKey)), in: controller, services) }
        // Both workspaces warm: each showed once and stays mounted.
        away()
        await session.settle()
        back()
        await session.settle()
        let acted = try session.content
        let other = try #require(controller.parked[otherKey], "fixture: the window did not keep workspace 2 mounted")
        let panes = Array(acted.panes.values) + Array(other.panes.values)
        let selection = { Dictionary(uniqueKeysWithValues: panes.map { ($0.paneKey, $0.stripModel.selectedID?.rawValue ?? "-") }) }
        let maps = { panes.reduce(0) { $0 + $1.debugTabItemMaps } }
        let strips = { panes.reduce(0) { $0 + $1.debugSnapshotRuns } }
        let window = try #require(controller.window)
        let titleSets = Count()
        // The title reports each set through KVO, in the set's own call on the main thread.
        let observation = window.observe(\.title, options: [.new]) { _, _ in MainActor.assumeIsolated { titleSets.value += 1 } }
        defer { observation.invalidate() }

        var round = Round()
        let before = selection()
        let (maps0, strips0, moves0) = (maps(), strips(), provider.view.moves)
        let wakesAway = try await session.measure(away)
        try #require(controller.state.workspaceID == otherKey, "fixture: the switch showed \(controller.state.workspaceID ?? "nothing")")
        let wakesBack = try await session.measure(back)
        try #require(controller.state.workspaceID == ActionWakesSession.actedKey, "fixture: the switch back showed \(controller.state.workspaceID ?? "nothing")")
        round.wakes = wakesAway.total + wakesBack.total
        round.tabItemMaps = maps() - maps0
        round.stripMaps = strips() - strips0
        round.titleSets = titleSets.value
        round.pageMoves = provider.view.moves - moves0
        round.sameSelection = selection() == before

        // A tab title changes in the parked workspace (pane 12's second terminal, behind the page): it maps nothing
        // while parked, and the switch back maps that tab only.
        away()
        await session.settle()
        let parked = maps()
        session.apply([.titleChanged(surface: ActionWakesSession.surface(1, 6), title: "vim", activity: nil)])
        await session.settle()
        round.parkedMaps = maps() - parked
        let shownAgain = maps()
        back()
        await session.settle()
        round.mapsAfterChange = maps() - shownAgain
        return round
    }

    @Test(.timeLimit(.minutes(10)))
    func aSwitchCostsTheSameInALargeSessionAsInASmallOne() async throws {
        let small = try await Self.round(others: Self.small)
        let large = try await Self.round(others: Self.large)
        #expect(small == large, "a switch away and back with \(Self.small) other workspaces: \(small); with \(Self.large): \(large)")
    }

    @Test(.timeLimit(.minutes(10)), arguments: [small, large])
    func aSwitchBackMapsOnlyWhatChangedAndKeepsWhatShows(_ others: Int) async throws {
        let round = try await Self.round(others: others)
        #expect(round.tabItemMaps == 0, "a switch away and back between two warm workspaces mapped \(round.tabItemMaps) tab items (nothing changed)")
        #expect(round.titleSets == 2, "a switch away and back set the window title \(round.titleSets) times, not once per switch")
        #expect(round.pageMoves == 0, "the page left the window \(round.pageMoves) times on a switch away and back (a hidden workspace keeps its views)")
        #expect(round.sameSelection, "a pane shows another tab after a switch away and back")
        #expect(round.parkedMaps == 0, "a tab title change in a parked workspace mapped \(round.parkedMaps) tab items")
        #expect(round.mapsAfterChange == 1, "the switch back after one tab title changed mapped \(round.mapsAfterChange) tab items, not that tab only")
    }
}
