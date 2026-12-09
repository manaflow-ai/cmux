import AppKit
import CmuxNextDesign
@testable import CmuxNextSidebar
import CmuxNextTestSupport
import Observation
import Testing

/// A change of the rows that nobody in this window asked for waits under a held drag (`SidebarHeldDragChangeTests`),
/// but the pass that makes it still ran in the carry: at each one the app named every listed workspace's row again on
/// the main thread, for rows the list then kept back. user, 2026-12-08: "workspace dragging while scrolling fast is
/// alright but there are still some lost frames ... we need to make it perfectly smooth." The pass waits under the
/// drag now (`SidebarListView+HeldRowsPass`, `SidebarSameTurn`) and runs once at the release, before the drop is read.
/// Counts of runs of the pass, not times.
///
/// The list is `SidebarRowDragRebaseTests`' (loose `w1` to `w4` over group `g` of `m1`, `m2`). The pass is one made
/// here on the window's own observer (`SidebarSameTurn`), as the app's bridge registers its rows pass: it reads what a
/// turn and a close write, sets the rows they leave, and answers the observer's question by id as the store does.
@MainActor @Suite(.serialized, .closesItsWindows) struct SidebarHeldDragRowsPassTests {
    typealias D = SidebarRowEdgeReorderDocDragTests
    typealias R = SidebarRowDragRebaseTests
    typealias H = SidebarHeldDragChangeTests

    /// What the rows pass reads, as the app's reads its store.
    @MainActor @Observable final class Source {
        /// Each turn of a chat writes it.
        var turns = 0
        /// The workspaces another client closed: the store lists them no more.
        var closed: Set<String> = []
    }

    /// The runs of the rows pass, what it has set, and each question the waiting pass asked the store.
    @MainActor final class Runs {
        var count = 0
        var changed = false
        var removed: Set<String> = []
        /// The ids of each lookup by id made while the pass waited.
        var asked: [[String]] = []
    }

    /// A rows pass over `list`'s model: it reads `source`, from the first turn on sets the rows as `edit` leaves them,
    /// takes out each closed workspace's row, and shows each set as the sidebar's observer of a structural change
    /// does. Its observer draws into a sidebar view of its own on the same model, which no window shows.
    static func pass(_ list: SidebarListView, _ source: Source,
                     _ edit: @escaping @MainActor @Sendable (inout [SidebarNode]) -> Void) -> (passes: SidebarSameTurn, runs: Runs) {
        list.pointerIsOverList = { _ in false } // only a drag holds a change here, wherever the Mac's pointer is
        let host = SidebarView(model: list.model, design: DesignSettings())
        host.frame = NSRect(x: 0, y: 0, width: 240, height: 600)
        let passes = SidebarSameTurn(view: host), runs = Runs()
        passes.observe(listsRows: true, storeLists: { ids in
            runs.asked.append(ids.map(\.rawValue))
            return ids.allSatisfy { !source.closed.contains($0.rawValue) }
        }, { (source.turns, source.closed) }) { value in
            let (turns, closed) = value
            runs.count += 1
            if turns > 0, !runs.changed {
                runs.changed = true
                _ = H.change(list) { edit(&$0) }
            }
            guard closed != runs.removed else { return }
            runs.removed = closed
            _ = H.change(list) { nodes in nodes.removeAll { node in closed.contains { R.isRow(node, $0) } } }
        }
        return (passes, runs)
    }

    /// Lets the passes' own hops run.
    static func hops() async throws { try await Task.sleep(for: .milliseconds(80)) }

    /// Five turns land while `w1` is held after `w2`: the rows pass does not run, the rows stay as the drag shows
    /// them and the carry goes on; the release runs the pass once, shows the row a turn opened and lands `w1` after the
    /// row its gap was under. While it waited the pass asked the store for the carried workspace alone.
    @Test func theRowsPassWaitsUnderAHeldDragAndRunsOnceAtTheRelease() async throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        let source = Source()
        let (passes, runs) = Self.pass(list, source) { $0.insert(H.opened("n"), at: 0) }
        defer { passes.cancel() }
        try await Self.hops()
        try #require(runs.count == 1, "fixture: the pass made \(runs.count) first runs")
        try R.holdW1AfterW2(list)
        try #require(list.heldDrag.isOn && !list.model.followsUserIntent && list.holdsModelChangeNow,
                     "fixture: a change would not wait under this drag")
        let look = R.shown(list)

        for _ in 0..<5 {
            source.turns += 1
            try await Self.hops()
        }

        print("HELD-DRAG-PASS row: turns under the held drag=5 runs of the rows pass while held=\(runs.count - 1)")
        #expect(runs.count == 1, "the rows pass ran \(runs.count - 1) times under the held drag")
        #expect(list.drag != nil && R.shown(list) == look, "the rows changed under the held drag: \(R.shown(list))")
        #expect(!runs.asked.isEmpty && runs.asked.allSatisfy { $0 == ["w1"] }, "the waiting pass asked the store for \(runs.asked)")
        try H.carry(list, under: "w3")
        #expect(runs.count == 1, "a new slot ran the rows pass")
        #expect(R.shown(list) == ["w2", "w3", "w1", "w4", "m1", "m2"], "the look at the next slot: \(R.shown(list))")

        D.drop(list)
        print("HELD-DRAG-PASS row: runs of the rows pass at the release=\(runs.count - 1)")
        #expect(runs.count == 2, "the release ran the rows pass \(runs.count - 1) times, not once")
        #expect(list.drag == nil && !list.holdsModelChange, "the release did not end the drag and show the change")
        #expect(list.displayed.row(for: .workspace(WorkspaceID("n"))) != nil, "the release does not show the row a turn opened")
        #expect(drops.targets.count == 1, "the drop sent \(drops.targets)")
        #expect(R.rows(of: list, after: drops.targets.first, moving: "w1") == ["n", "w2", "w3", "w1", "w4", "m1", "m2"],
                "the drop \(drops.targets) does not land the row between the rows its gap was shown between")
        try await Self.hops()
        #expect(runs.count == 2, "the pass ran again after the release with nothing changed")
    }

    /// The user asks for something while the drag is held (a shortcut): the pass that waited runs on its next hop, and
    /// from then on a change shows at once, as a change the user asked for does under a held drag.
    @Test func aRequestOfTheUsersWhileHoldingRunsThePassAtOnce() async throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        let source = Source()
        let (passes, runs) = Self.pass(list, source) { $0.insert(H.opened("n"), at: 0) }
        defer { passes.cancel() }
        try await Self.hops()
        try R.holdW1AfterW2(list)
        source.turns += 1
        try await Self.hops()
        #expect(runs.count == 1 && !R.shown(list).contains("n"), "the rows pass ran \(runs.count - 1) times under the held drag")

        list.model.noteUserIntent()
        try await Self.hops()

        #expect(runs.count == 2, "the user's request ran the waiting pass \(runs.count - 1) times")
        #expect(list.drag != nil && R.shown(list).contains("n"), "the change did not show at once after the user's request")
        source.turns += 1
        try await Self.hops()
        #expect(runs.count == 3, "after the user's request a turn's pass still waited under the drag")
        D.drop(list)
        #expect(list.drag == nil, "the release did not end the drag")
    }

    /// The drag is cancelled with a pass waiting: the pass runs on its hop after the cancel, and the rows at rest show
    /// the change. Nothing is dropped.
    @Test func aCancelledDragRunsTheWaitingPassAfterIt() async throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        let source = Source()
        let (passes, runs) = Self.pass(list, source) { $0.insert(H.opened("n"), at: 0) }
        defer { passes.cancel() }
        try await Self.hops()
        try R.holdW1AfterW2(list)
        source.turns += 1
        try await Self.hops()
        try #require(runs.count == 1, "the rows pass ran \(runs.count - 1) times under the held drag")

        list.cancelDrag()
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        try await Self.hops()

        #expect(runs.count == 2, "the cancel ran the waiting pass \(runs.count - 1) times")
        #expect(list.drag == nil && drops.targets.isEmpty, "the cancel dropped \(drops.targets)")
        #expect(R.shown(list) == ["n", "w1", "w2", "w3", "w4", "m1", "m2"], "the rows at rest after the cancel: \(R.shown(list))")
    }

    /// Another client closes the workspace that is carried. The waiting pass asks the store for that workspace by id
    /// at each change that lands under the drag: it is gone, so the pass runs at once and its change ends the drag,
    /// as it did before the pass waited. Nothing is dropped. With a turn's pass waiting already (`afterATurn`), and as
    /// the first change under the drag.
    @Test(arguments: [true, false]) func aCarriedWorkspaceClosedElsewhereEndsItsDragAtOnce(afterATurn: Bool) async throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        let source = Source()
        let (passes, runs) = Self.pass(list, source) { $0.insert(H.opened("n"), at: 0) }
        defer { passes.cancel() }
        try await Self.hops()
        try R.holdW1AfterW2(list)
        if afterATurn {
            source.turns += 1
            try await Self.hops()
            try #require(runs.count == 1 && list.drag != nil, "the rows pass ran \(runs.count - 1) times under the held drag")
        }

        source.closed.insert("w1")
        try await Self.hops()

        #expect(runs.count == 2, "the close of the carried workspace ran the waiting pass \(runs.count - 1) times")
        #expect(list.drag == nil, "the carried workspace closed and its drag is still held")
        if let landing = list.landing { list.finishLand(landing, then: nil) }
        #expect(drops.targets.isEmpty, "the close dropped \(drops.targets)")
        #expect(R.shown(list) == (afterATurn ? ["n"] : []) + ["w2", "w3", "w4", "m1", "m2"], "the rows after the close: \(R.shown(list))")
        #expect(!runs.asked.isEmpty && runs.asked.allSatisfy { $0 == ["w1"] }, "the waiting pass asked the store for \(runs.asked)")
    }

    /// A held group that another client deletes: no lookup is made for a group, so the pass that says so waits, and
    /// the release runs it, ends the drag and sends no drop of a group that is gone.
    @Test func aHeldGroupDeletedElsewhereEndsItsDragAtTheRelease() async throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        let source = Source()
        let (passes, runs) = Self.pass(list, source) { nodes in
            nodes.removeAll { node in
                if case .group = node { return true }
                return false
            }
        }
        defer { passes.cancel() }
        try await Self.hops()
        _ = try SidebarGroupLiftBaseTests.lift(GroupID("g"), in: list)
        try #require(!list.model.followsUserIntent && list.holdsModelChangeNow, "fixture: a change would not wait under this drag")
        source.turns += 1
        try await Self.hops()
        #expect(runs.count == 1 && list.drag != nil, "the rows pass ran \(runs.count - 1) times under the held group")
        #expect(runs.asked.isEmpty, "the waiting pass asked the store for \(runs.asked) under a group's drag")

        D.drop(list)

        #expect(runs.count == 2, "the release ran the rows pass \(runs.count - 1) times, not once")
        #expect(list.drag == nil && drops.targets.isEmpty, "the release dropped a group that is gone: \(drops.targets)")
        #expect(R.shown(list) == ["w1", "w2", "w3", "w4"], "the rows after the release: \(R.shown(list))")
    }

    /// A drag that stops holding changes while a pass waits (here the list's own word, taken back in the carry; in the
    /// app a card carried over the band, or a base that has to be made again): the drag's next look lets the pass run
    /// on its hop, and its change shows under the drag, as it does under a drag that holds none.
    @Test func aDragThatStopsHoldingRunsTheWaitingPassAtItsNextLook() async throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        let source = Source()
        let (passes, runs) = Self.pass(list, source) { $0.insert(H.opened("n"), at: 0) }
        defer { passes.cancel() }
        try await Self.hops()
        try R.holdW1AfterW2(list)
        source.turns += 1
        try await Self.hops()
        try #require(runs.count == 1 && list.heldDrag.passWaits, "the rows pass ran \(runs.count - 1) times under the held drag")

        list.heldDrag.isOn = false
        try await Self.hops()
        #expect(runs.count == 1, "the waiting pass ran before the drag's next look")
        try H.carry(list, under: "w3")
        try await Self.hops()

        #expect(runs.count == 2, "the drag's next look ran the waiting pass \(runs.count - 1) times")
        #expect(list.drag != nil && R.shown(list).contains("n"), "the change did not show under a drag that holds none: \(R.shown(list))")
        D.drop(list)
        #expect(list.drag == nil, "the release did not end the drag")
    }

    /// With the switch off the pass runs under the held drag as it did, and the list keeps its change back as it
    /// does without this (`SidebarHeldDragChangeTests`): the release shows it.
    @Test func withTheSwitchOffThePassRunsUnderTheHeldDrag() async throws {
        let drops = D.Drops()
        let (list, window) = R.list(drops, loose: ["w1", "w2", "w3", "w4"])
        defer { window.close() }
        list.heldDrag.holdsPass = false
        let source = Source()
        let (passes, runs) = Self.pass(list, source) { $0.insert(H.opened("n"), at: 0) }
        defer { passes.cancel() }
        try await Self.hops()
        try R.holdW1AfterW2(list)

        source.turns += 1
        try await Self.hops()

        #expect(runs.count == 2, "with the switch off the rows pass ran \(runs.count - 1) times under the held drag")
        #expect(list.drag != nil && list.holdsModelChange && !R.shown(list).contains("n"), "the list showed the change under the held drag")
        D.drop(list)
        #expect(runs.count == 2, "the release ran the rows pass with the switch off")
        #expect(list.drag == nil && R.shown(list).contains("n"), "the release does not show the row a turn opened")
    }
}
