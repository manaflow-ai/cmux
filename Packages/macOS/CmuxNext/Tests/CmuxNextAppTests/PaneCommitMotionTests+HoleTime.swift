import AppKit
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`, the start of a hole's copied move: a second act copies the first act's moves of the panes
/// that cut a hole into the hole's parts. The render server gives a move its start at its commit, in the time of the
/// layer that has it; a hole's part hangs in a mask of another pane, so the copy takes that start in the part's time.
extension PaneCommitMotionTests {
    /// The first close's moves have their start (as the render server sets it at their commit) when a second close
    /// comes, and the panes that cut the hole have another time than the pane under (a time offset of their own). Each
    /// hole's copy of the first act starts when the move of its pane started, not that offset later or earlier.
    @Test func aHolesCopyOfAnEarlierActStartsWithItsPaneInAnotherLayersTime() throws {
        let (start, first, second, leaving) = Self.twoActs("close, then close")
        let (harness, screen) = try Self.resting(start, focused: "a")
        defer { harness.window.closeAfterTest() }
        Self.show(first, in: harness, frames: 2)
        try #require(Self.inFlight(screen), "SETUP: the first act shows in one frame")
        let act = try #require(Self.acts(on: screen).first)
        let hosts = Self.hosts(of: screen), under = leaving.compactMap { hosts[$0] }
        try #require(under.count == leaving.count, "SETUP: a pane that the close took out does not show under the others")
        // The first act's commit, two display frames ago, in every layer's own time; the panes over the hole run 7 s ahead.
        let commit = CACurrentMediaTime() - 2 * Self.dt
        for host in hosts.values {
            guard let layer = host.layer else { continue }
            if !under.contains(where: { $0 === host }) { layer.timeOffset = 7 }
            for key in layer.animationKeys() ?? [] where Self.act(of: key) == act {
                guard let move = layer.animation(forKey: key)?.copy() as? CAAnimation else { continue }
                move.beginTime = layer.convertTime(commit, from: nil)
                layer.add(move, forKey: key)
            }
        }
        Self.show(second, in: harness)
        try #require(Self.inFlight(screen), "SETUP: the second act ends the motion")
        #expect(Self.expectHolesMoveWithTheirPanes(on: screen, "a copy of an act with a start") > 0, "SETUP: no hole moves")
    }
}
