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
            nudge.turnEnded()
            seen.append(layer.opacity)
        }
        for (before, after) in zip(seen, seen.dropFirst()) { #expect(before != after) }
        // Two steps in one commit (a frame, then the refresh before the run loop waits) still change the value sent.
        for index in 2..<seen.count { #expect(seen[index] != seen[index - 2]) }
        #expect(seen.allSatisfy { $0 > 0.999 })  // no display shows the difference
    }

    @Test func theRunLoopEndsTheTurn() {
        let nudge = RemoteLayerFrameNudge(view: NSView())
        let layer = CALayer()
        nudge.host(layer)
        nudge.helperCommitted()
        #expect(nudge.steppedThisTurn)
        // A timer far off keeps the mode from being empty, so one pass of it runs the performed blocks.
        let keepAlive = Timer(timeInterval: 3600, repeats: false) { _ in }
        RunLoop.main.add(keepAlive, forMode: .default)
        defer { keepAlive.invalidate() }
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
        #expect(!nudge.steppedThisTurn)
        let before = nudge.steps
        nudge.helperCommitted()
        #expect(nudge.steps == before + 1)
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
