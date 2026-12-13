import AppKit
@testable import CmuxNextRemoteLayerPane
import CmuxRemoteLayerWire
import QuartzCore
import Testing

/// cmux's side of `frame`: each of the helper's commits gets one of cmux's window, so the window server shows it.
@MainActor @Suite(.serialized)
struct RemoteLayerFrameNudgeTests {
    @Test func aBurstOfFramesStepsOnceThenOnceMoreAtTheNextRefresh() {
        let nudge = RemoteLayerFrameNudge(view: NSView())
        let layer = CALayer()
        nudge.host(layer)
        #expect(layer.opacity == 1)
        for _ in 0..<5 { nudge.helperCommitted() }  // five frames read in one run-loop turn
        #expect(nudge.framesSeen == 5)
        #expect(nudge.steps == 1)
        let first = layer.opacity
        #expect(first != 1)
        #expect(nudge.refreshed())  // the trailing step; the refreshes go on while frames come
        #expect(nudge.steps == 2)
        #expect(layer.opacity != first)
        #expect(!nudge.refreshed())  // no frame since: the client idles
        #expect(nudge.steps == 2)
    }

    @Test func stepsNeverRepeatTheValueBefore() {
        let nudge = RemoteLayerFrameNudge(view: NSView())
        let layer = CALayer()
        nudge.host(layer)
        var seen: [Float] = [layer.opacity]
        for _ in 0..<6 {
            nudge.helperCommitted()
            seen.append(layer.opacity)
            #expect(nudge.refreshed())
            seen.append(layer.opacity)
        }
        #expect(nudge.steps == 12)
        for (before, after) in zip(seen, seen.dropFirst()) { #expect(before != after) }
        // Two steps in one commit of cmux's still change the value it sends.
        for index in 2..<seen.count { #expect(seen[index] != seen[index - 2]) }
        #expect(seen.allSatisfy { $0 > 0.999 })  // no display shows the difference
    }

    @Test func atMostTwoStepsARefreshHoweverManyFramesCome() {
        let nudge = RemoteLayerFrameNudge(view: NSView())
        let layer = CALayer()  // the nudge holds it weakly: the pane's layer tree owns it
        nudge.host(layer)
        for refresh in 1...5 {
            for _ in 0..<4 { nudge.helperCommitted() }  // a helper sending far more frames than the screen shows
            #expect(nudge.steps == refresh * 2 - 1)  // the first at once
            #expect(nudge.refreshed())
            #expect(nudge.steps == refresh * 2)  // and the trailing one
        }
        #expect(nudge.framesSeen == 20)
        #expect(!nudge.refreshed())  // no frame since: the client idles
        #expect(nudge.steps == 10)
        withExtendedLifetime(layer) {}
    }

    @Test func withoutAPictureFramesAreOnlyCounted() {
        let nudge = RemoteLayerFrameNudge(view: NSView())
        nudge.helperCommitted()
        #expect(nudge.framesSeen == 1)
        #expect(nudge.steps == 0)
        #expect(!nudge.refreshed())
        let layer = CALayer()
        nudge.host(layer)
        nudge.helperCommitted()
        #expect(nudge.steps == 1)
        nudge.host(nil)  // the helper ended
        #expect(!nudge.refreshed())
        #expect(nudge.steps == 1)
    }

    /// A window in a live resize commits at each resize step, about twice a refresh: a `frame` steps nothing at once
    /// (eight panes stepping at once cost an 8-pane live resize 6 points of missed frames, 2026-12-13), and the refresh
    /// steps once for the `frame`s no resize step's commit came after.
    @Test func inALiveResizeFramesWaitForTheRefresh() {
        let window = StandInLiveResize()
        let nudge = RemoteLayerFrameNudge(view: NSView()) { window.live }
        let layer = CALayer()
        nudge.host(layer)
        for _ in 0..<4 { nudge.helperCommitted() }
        #expect(nudge.steps == 0)  // no commit of cmux's window of its own
        #expect(nudge.waits == 4)
        #expect(layer.opacity == 1)
        #expect(nudge.refreshed())  // no resize step since: the refresh shows them
        #expect(nudge.steps == 1)
        #expect(layer.opacity != 1)
        #expect(!nudge.refreshed())
        window.live = false  // the resize ended: a frame steps at once again
        nudge.helperCommitted()
        #expect(nudge.steps == 2)
        #expect(nudge.waits == 4)
    }

    @Test func aResizeStepsCommitAfterTheFramesLeavesTheRefreshNothingToStep() {
        let nudge = RemoteLayerFrameNudge(view: NSView()) { true }
        let layer = CALayer()
        nudge.host(layer)
        for _ in 0..<50 {  // a long drag: frames and resize steps, two steps a refresh
            nudge.helperCommitted()
            nudge.windowCommits()  // the next resize step's commit shows the helper's picture
            nudge.helperCommitted()
            nudge.windowCommits()
            #expect(!nudge.refreshed())
        }
        #expect(nudge.steps == 0)
        nudge.helperCommitted()  // the last picture, drawn for the last resize step
        #expect(nudge.refreshed())  // gets its step
        #expect(nudge.steps == 1)
        withExtendedLifetime(layer) {}
    }

    @Test func outsideALiveResizeAWindowCommitLeavesBothSteps() {
        let nudge = RemoteLayerFrameNudge(view: NSView()) { false }
        let layer = CALayer()
        nudge.host(layer)
        nudge.helperCommitted()
        #expect(nudge.steps == 1)
        nudge.windowCommits()
        #expect(nudge.refreshed())  // the trailing step, for a commit the window server took after cmux's
        #expect(nudge.steps == 2)
        #expect(nudge.waits == 0)
    }

    @Test func theDebugSwitchStepsAtOnceInALiveResize() {
        let nudge = RemoteLayerFrameNudge(view: NSView()) { true }
        let layer = CALayer()
        nudge.host(layer)
        nudge.waitsInLiveResize = false
        nudge.helperCommitted()
        nudge.windowCommits()
        #expect(nudge.steps == 1)
        #expect(nudge.refreshed())
        #expect(nudge.steps == 2)
        #expect(nudge.waits == 0)
    }
}

/// Whether a stand-in window is in a live resize.
@MainActor
private final class StandInLiveResize {
    var live = true
}
