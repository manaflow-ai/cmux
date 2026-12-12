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
}
