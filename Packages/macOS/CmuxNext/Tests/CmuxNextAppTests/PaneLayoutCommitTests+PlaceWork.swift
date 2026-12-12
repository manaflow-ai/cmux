import AppKit
import CmuxNextTestSupport
@testable import CmuxNextLayout
import Testing

/// `PaneLayoutCommitTests`, the work a layout change keeps for the pass that shows it (`ScreenContentView+PlaceWork`):
/// what a pane the change brings in shows first, and what a pane it takes out stops showing, change in that pass, so in
/// the frame that shows the change. A user's film of a tab dropped into another pane: the pane it left stood empty for
/// three refreshes before it closed, because its content had gone in the drop's turn and its close showed at a later
/// frame tick. The work runs as the pass's first step, while the screen still shows the layout before the change.
extension PaneLayoutCommitTests {
    /// What the kept work did (the layout keeps the work: it writes to an object).
    final class Ran {
        /// The steps that ran, in order.
        var steps: [String] = []
        /// Read inside a work: whether its pane still waited for its pass, and whether the screen still showed the layout
        /// from before the change.
        var waitedInside: Bool?
        var oldShownInside: Bool?
    }

    /// A pane a held change brings in waits for its first place from the change's turn. Work kept for it runs once, at
    /// the start of the frame tick that shows the change: every take, then every swap, with the old layout still on
    /// screen and the pane no longer waiting. Not in the change's turn, not at a tick that still waits, not at a report.
    @Test func aNewPanesWorkRunsAtTheStartOfThePassThatShowsItsChange() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen), root = harness.root
        let style = root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))
        let ran = Ran()
        let atRest = root.beforePlacing(Self.left, .take) { ran.steps.append("a pane at rest") }
        #expect(!atRest && !root.awaitsFirstPlace(Self.left), "a pane at rest waits for its first place")

        harness.model.apply(screens: Self.pairSplit(.horizontal))
        let new = Rest(harness.model.screens, in: screen, style: style)
        root.syncWithModel()
        #expect(root.awaitsFirstPlace(Self.added), "the new pane does not wait for its first place in the change's turn")
        #expect(!root.awaitsFirstPlace(Self.left) && !root.awaitsFirstPlace(Self.right) && !root.leavesAtItsPass(Self.added),
                "a pane the change did not bring in waits for its first place, or the new pane leaves")
        let swap = root.beforePlacing(Self.added, .swap) { ran.steps.append("swap") }
        let replaced = root.beforePlacing(Self.added, .take) { ran.steps.append("a take that a later one replaced") }
        let take = root.beforePlacing(Self.added, .take) {
            ran.steps.append("take")
            ran.waitedInside = root.awaitsFirstPlace(Self.added)
            ran.oldShownInside = old.isShown(by: Self.shown(screen))
        }
        let other = root.beforePlacing(Self.right, .take) { ran.steps.append("a pane the change did not bring in") }
        #expect(swap && replaced && take, "work for a new pane is not kept before its pass")
        #expect(!other, "work is kept for a pane the change neither brings in nor takes out")
        #expect(ran.steps.isEmpty, "the work ran in the change's own turn, before its pass: \(ran.steps)")

        #expect(root.advanceFrame(PaneMotionBench.frameBudget), "a change that waits asks for no more frames")
        #expect(ran.steps.isEmpty && root.awaitsFirstPlace(Self.added), "the work ran at a tick that did not show the change: \(ran.steps)")
        left.report()
        #expect(ran.steps.isEmpty, "the report ran the work outside a frame tick: \(ran.steps)")
        #expect(!root.advanceFrame(PaneMotionBench.frameBudget), "frames run on after the change showed")
        #expect(ran.steps == ["take", "swap"], "the pass ran \(ran.steps), not the take and then the swap, once each")
        #expect(ran.waitedInside == false, "inside its work the new pane still waits for its first place")
        #expect(ran.oldShownInside == true, "the work ran after the pass had placed a pane or hidden what the change took out")
        #expect(new.isShown(by: Self.shown(screen)), "the pass that ran the work does not show the new layout")
        #expect(!root.awaitsFirstPlace(Self.added), "a placed pane still waits for its first place")
        let late = root.beforePlacing(Self.added, .take) { ran.steps.append("after the pass") }
        #expect(!late, "work is kept for a pane after its pass")
        for _ in 0..<3 { _ = root.advanceFrame(PaneMotionBench.frameBudget) }
        #expect(ran.steps == ["take", "swap"], "kept work ran again, or work kept after the pass ran: \(ran.steps)")
    }

    /// A pane a held change takes out still shows until the pass that shows the change, and work kept for it runs at
    /// the start of that pass, while it still shows: what it shows can stay until the frame that hides it.
    @Test func aLeavingPanesWorkRunsAtTheStartOfThePassThatHidesIt() throws {
        let harness = Harness(Self.pairSplit(.horizontal), focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let screen = try #require(harness.screen), root = harness.root
        let style = root.context.style
        let old = Rest(harness.model.screens, in: screen, style: style)
        let left = try #require(harness.provider.surface(Self.left))
        let ran = Ran()
        let atRest = root.beforePlacing(Self.added, .swap) { ran.steps.append("a pane at rest") }
        #expect(!atRest && !root.leavesAtItsPass(Self.added), "a pane at rest leaves")

        // The pane beside `left` closes: `left` takes its room, so the change waits for `left`'s surface.
        harness.model.apply(screens: Self.pair)
        let new = Rest(harness.model.screens, in: screen, style: style)
        root.syncWithModel()
        #expect(root.leavesAtItsPass(Self.added) && !root.awaitsFirstPlace(Self.added), "the closed pane does not leave at its pass in the change's turn")
        #expect(!root.leavesAtItsPass(Self.left) && !root.leavesAtItsPass(Self.right), "a pane the change kept leaves")
        #expect(old.isShown(by: Self.shown(screen)), "the change's own turn shows the new layout")
        let swap = root.beforePlacing(Self.added, .swap) {
            ran.steps.append("swap")
            ran.waitedInside = root.leavesAtItsPass(Self.added)
            ran.oldShownInside = old.isShown(by: Self.shown(screen))
        }
        let take = root.beforePlacing(Self.added, .take) { ran.steps.append("take") }
        #expect(swap && take, "work for a leaving pane is not kept before its pass")

        _ = root.advanceFrame(PaneMotionBench.frameBudget)
        #expect(ran.steps.isEmpty && root.leavesAtItsPass(Self.added) && old.isShown(by: Self.shown(screen)),
                "the work ran, or the pane went, at a tick that did not show the change: \(ran.steps)")
        left.report()
        #expect(ran.steps.isEmpty, "the report ran the work outside a frame tick: \(ran.steps)")
        _ = root.advanceFrame(PaneMotionBench.frameBudget)
        #expect(ran.steps == ["take", "swap"], "the pass ran \(ran.steps), not the take and then the swap, once each")
        #expect(ran.waitedInside == false, "inside its work the leaving pane still waits for its pass")
        #expect(ran.oldShownInside == true, "the work ran after the pass had hidden the pane or placed another")
        #expect(new.isShown(by: Self.shown(screen)), "the pass that ran the work does not show the new layout")
        #expect(!root.leavesAtItsPass(Self.added), "a pane the pass hid still leaves at its pass")
        let late = root.beforePlacing(Self.added, .swap) { ran.steps.append("after the pass") }
        #expect(!late, "work is kept for a pane after its pass")
        Self.rest(harness)
        #expect(ran.steps == ["take", "swap"], "kept work ran again, or work kept after the pass ran: \(ran.steps)")
    }

    /// A new pane the layout takes back before any pass placed it (a split undone in the same wait) waits for its first
    /// place no more, at once. Work kept for it is not left waiting: the screen's next pass runs it, once.
    @Test func aPaneTakenBackBeforeItsPassStopsWaitingAndItsWorkRunsAtTheNextPass() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let root = harness.root
        harness.model.apply(screens: Self.pairSplit(.horizontal))
        root.syncWithModel()
        let ran = Ran()
        let take = root.beforePlacing(Self.added, .take) { ran.steps.append("take") }
        #expect(take && root.awaitsFirstPlace(Self.added), "SETUP: the new pane does not wait for its first place")

        harness.model.apply(screens: Self.pair)
        root.syncWithModel()
        #expect(!root.awaitsFirstPlace(Self.added), "a pane the layout took back out still waits for its first place")
        #expect(ran.steps.isEmpty, "the work ran outside a pass: \(ran.steps)")
        var ticks = 0
        while ran.steps.isEmpty, ticks <= ScreenContentView.commitBound + 1 {
            _ = root.advanceFrame(PaneMotionBench.frameBudget)
            ticks += 1
        }
        #expect(ran.steps == ["take"], "the screen's next pass did not run the work kept for a pane that went: \(ran.steps) after \(ticks) ticks")
        Self.rest(harness)
        #expect(ran.steps == ["take"], "kept work ran again: \(ran.steps)")
    }

    /// A change shown in its own turn (its root runs no frames: nothing to wait for): a new pane waits for its first
    /// place while its content is made, as an app's pane shows its first tab inside its make, and work kept there runs
    /// in that same turn.
    @Test func workKeptWhileANewPanesContentIsMadeRunsInAChangeShownInItsOwnTurn() throws {
        let harness = Harness(Self.pair, focused: Self.left, holds: false)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let root = harness.root
        // Out of its window the root runs no frames, and a change shows in the turn that makes it.
        harness.window.contentView = NSView()
        let ran = Ran()
        harness.provider.onMake = { pane in
            ran.waitedInside = root.awaitsFirstPlace(pane)
            let kept = root.beforePlacing(pane, .take) { ran.steps.append("take \(pane.rawValue)") }
            ran.steps.append(kept ? "kept" : "not kept")
        }
        harness.model.apply(screens: Self.pairSplit(.horizontal))
        root.syncWithModel()
        #expect(ran.waitedInside == true, "a new pane does not wait for its first place while its content is made")
        #expect(ran.steps == ["kept", "take \(Self.added.rawValue)"], "the turn that showed the change did not run the work kept in the make: \(ran.steps)")
        #expect(!root.awaitsFirstPlace(Self.added), "a pane the change's own turn placed still waits for its first place")
    }
}
