import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`: when a move's clock starts.
///
/// A move that begins with its commit is on its way before a frame shows it, and a split's spring is short: a tab
/// dropped on a pane's edge showed its new pane first at a third of the screen's height, not at the edge that it comes
/// from (the report: the pane goes to its place late and with a jump). A split's moves now begin one refresh after the
/// pass that adds them and have where the panes showed until then, so the frame that first shows the split shows the
/// new pane nearer its edge. A close and a zoom begin with their commit, as before.
extension PaneCommitMotionTests {
    /// The animations of the motion on the pane hosts' layers of `screen`: each move, and each step that hides a layer
    /// until it has room. The steps that end the motion are not among them.
    static func motions(on screen: ScreenContentView) -> [(layer: CALayer, animation: CAAnimation)] {
        hosts(of: screen).values.compactMap(\.layer).flatMap { layer in
            (layer.animationKeys() ?? []).filter { $0.hasPrefix("pane.commit.") && $0 != PaneCommitMotion.endOpacityKey }
                .compactMap { key in layer.animation(forKey: key).map { (layer: layer, animation: $0) } }
        }
    }

    /// Each animation of a split begins at one time, a refresh after the pass that added it, and has its first value
    /// until then. The frame clock keeps the motion to that begin and the spring's time after it: `finish()` takes no
    /// spring off its layer before its end. A close's and a zoom's animations begin with their commit.
    @Test(arguments: PaneCommitMotionTests.acts)
    func aSplitsMoveBeginsOneRefreshAfterItsPass(_ act: Act) throws {
        let before = CACurrentMediaTime()
        let begun = try Self.begin(act)
        let after = CACurrentMediaTime()
        defer { begun.harness.window.closeAfterTest() }
        let found = Self.motions(on: begun.screen)
        try #require(!found.isEmpty, "no pane moves: the act shows in one frame")
        let lead = Self.lead(of: act, on: begun.screen)
        guard act.name.hasPrefix("split") else {
            #expect(lead == 0, "\(act.name) has a lead of \(lead) s")
            #expect(found.allSatisfy { $0.animation.beginTime == 0 }, "an animation of \(act.name) does not begin with its commit")
            return
        }
        try #require(lead > 0, "SETUP: a split's lead is \(lead) s")
        let begins = found.map { $0.layer.convertTime($0.animation.beginTime, to: nil) }
        for (begin, entry) in zip(begins, found) {
            #expect(begin >= before + lead && begin <= after + lead,
                    "an animation of the split begins \(begin - before) s after the test began; the pass was at most \(after - before) s after it, the lead is \(lead) s")
            #expect(entry.animation.fillMode == .backwards, "an animation of the split has no value before its begin: \(entry.animation.fillMode.rawValue)")
        }
        #expect((begins.max() ?? 0) - (begins.min() ?? 0) < 1e-6, "the split's animations begin at more than one time: \(Set(begins))")
        let time = found.map { $0.animation.duration }.max() ?? 0
        let (ticks, _) = Self.toTheEnd(begun.harness, begun.screen)
        #expect(Double(ticks) * Self.dt >= time + lead - 1e-3,
                "the frame clock ended the motion \(Double(ticks) * Self.dt) s after the frame that began it; its springs end \(time + lead) s after it")
    }
}
