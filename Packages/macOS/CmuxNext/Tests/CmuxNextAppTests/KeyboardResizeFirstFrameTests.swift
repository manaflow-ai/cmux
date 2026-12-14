import AppKit
import CmuxNextBridge
import CmuxNextDesign
@testable import CmuxNextLayout
import CmuxNextTestSupport
import Testing

/// RESIZE KEYS (lead 2026-11-02 21:1xZ, Lawrence's case "the first frame of the move is in the next refresh after the
/// key"): a keyboard resize press must start its spring in the key's own turn, so the very next display frame moves.
/// The press wrote the model and the layout heard it through its observation task, a later main-actor turn: a display
/// tick that ran first moved nothing, and the first moved frame came a refresh later.
@MainActor
@Suite(.closesItsWindows)
struct KeyboardResizeFirstFrameTests {
    typealias Harness = PaneResizeGestureTests.Harness

    /// Predict with the production stepper and compare to the actual coordinated step.
    /// One pane may be ready to snap while another pane or divider still moves.
    @Test(arguments: [false, true])
    func drawAheadMatchesCoordinatedGeometryStep(release: Bool) throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let screen = try #require(harness.root.screenViews["s"])
        let policy = MotionPolicy(speed: .fast, reduceMotion: false)
        let dt = 1.0 / 120
        var near = AnimatedFrame(CGRect(x: 0, y: 0, width: 100, height: 100))
        near.setTarget(CGRect(x: 0, y: 0, width: 100.015625, height: 100))
        var moving = AnimatedFrame(CGRect(x: 200, y: 0, width: 100, height: 100))
        moving.setTarget(CGRect(x: 200, y: 0, width: 140, height: 100))
        screen.releaseLanding = release
        for blocker in ["pane", "divider", "none"] {
            screen.paneFrames = ["p1": near, "p2": blocker == "pane" ? moving : AnimatedFrame(moving.rect)]
            screen.dividerFrames = blocker == "divider" ? [.split("x"): moving] : [:]
            var predicted: [PaneID: CGRect] = [:]
            screen.forEachDrawAheadRect(dt, policy: policy) { pane, _, rect in predicted[pane] = rect }
            _ = screen.advancePaneAndDividerSprings(dt, policy: policy)
            let actual = try #require(screen.paneFrames["p1"])
            #expect(predicted["p1"] == actual.rect, "\(blocker), release=\(release): predicted a different next frame")
            if blocker == "none" {
                #expect(actual.rect == actual.targetRect)
            } else {
                #expect(actual.rect != actual.targetRect, "the group must keep moving until every participant can land")
            }
            if blocker == "pane" {
                #expect(predicted["p2"] == screen.paneFrames["p2"]?.rect, "use the same spring as the actual frame")
            }
        }
    }

    @Test(arguments: [LayoutDirection.left, .right])
    func theDisplayFrameAfterThePressMoves(direction: LayoutDirection) throws {
        let harness = Harness()
        defer { harness.window.closeAfterTest() }
        let host = try #require(harness.root.context.hosts["p2"])
        let before = host.frame
        #expect(PaneResize.press("p2", direction, model: harness.model, view: harness.root))
        // No await and no sync: the next display frame comes right after the key's turn.
        harness.frame()
        #expect(host.frame != before, "the first display frame after the press did not move the pane")
    }
}
