import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import Testing

/// `PaneLayoutCommitTests`, a close (U-39): the pane that grows into a closed pane's place hears that its change takes a
/// pane out (``PaneCommitSurface/commitWillResize(by:closing:ready:)``), so a producer that would show a picture drawn
/// ahead before the commit (a Chromium page) draws none: the closed pane still shows until the commit, and that picture
/// showed inside the old pane, cut at its edge, before the pane moved. A split and a zoom are no close.
extension PaneLayoutCommitTests {
    @Test(arguments: ["close", "split right", "split down", "zoom"])
    func aResizedPaneHearsWhetherItsChangeClosesAPane(_ name: String) throws {
        let (before, after) = Self.layouts(of: Change(name: name, holds: false))
        let harness = Harness(before, focused: Self.left, holds: false, surfaces: true)
        defer { harness.window.closeAfterTest() }
        Self.rest(harness)
        let left = try #require(harness.provider.surface(Self.left))

        harness.model.apply(screens: after)
        harness.root.syncWithModel()
        #expect(left.asks.count == 1, "\(name): the resized pane's surface heard \(left.asks.count) sizes")
        #expect(left.closings == [name == "close"], "\(name): the surface heard closing \(left.closings)")
        left.report()
        for _ in 0..<4 { _ = harness.root.advanceFrame(PaneMotionBench.frameBudget) }
    }
}
