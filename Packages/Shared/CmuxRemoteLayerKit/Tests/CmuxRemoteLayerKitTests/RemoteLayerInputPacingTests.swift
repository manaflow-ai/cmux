import CmuxRemoteLayerWire
import Dispatch
import Testing
@testable import CmuxRemoteLayerKit

// Headless: the pacing rules only, no window or application.

@Suite("Pointer motion is coalesced")
struct RemoteLayerMotionBurstTests {
    static func mouse(_ seq: UInt64, _ kind: RemoteLayerMessage.MouseKind, button: Int = 0) -> RemoteLayerMessage.Mouse {
        .init(seq: seq, kind: kind, x: Double(seq), y: 0, button: button)
    }

    @Test("a burst of drags replays once, at the newest point, and only the first starts it")
    func burstReplaysNewest() {
        var burst = RemoteLayerMotionBurst()
        var starts = 0
        for seq in UInt64(1)...20 {
            let (first, started) = burst.hold(Self.mouse(seq, .dragged))
            #expect(first == nil)
            if started { starts += 1 }
        }
        #expect(starts == 1)
        #expect(burst.take() == Self.mouse(20, .dragged))
        #expect(burst.take() == nil)
    }

    @Test("a move after a drag, or another button's drag, replays the held one first")
    func transitionsAreKept() {
        var burst = RemoteLayerMotionBurst()
        _ = burst.hold(Self.mouse(1, .dragged))
        _ = burst.hold(Self.mouse(2, .dragged))
        let (first, started) = burst.hold(Self.mouse(3, .moved))
        #expect(first == Self.mouse(2, .dragged))
        #expect(started)
        let (other, _) = burst.hold(Self.mouse(4, .dragged, button: 1))
        #expect(other == Self.mouse(3, .moved))
        #expect(burst.take() == Self.mouse(4, .dragged, button: 1))
    }

    @Test("only moves and drags are motion: clicks, enters and exits are never held")
    func whatIsMotion() {
        #expect(RemoteLayerMotionBurst.isMotion(Self.mouse(1, .moved)))
        #expect(RemoteLayerMotionBurst.isMotion(Self.mouse(1, .dragged)))
        for kind: RemoteLayerMessage.MouseKind in [.down, .up, .entered, .exited] {
            #expect(!RemoteLayerMotionBurst.isMotion(Self.mouse(1, kind)))
        }
    }
}

@Suite("The accessibility tree is paced")
struct RemoteLayerAccessibilityPacingTests {
    static let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)

    @Test("the first tree goes at once; the next waits out the interval after it")
    func interval() {
        #expect(RemoteLayerAccessibilityPacing.wait(now: Self.start, resizeQuiet: nil, lastSent: nil) == nil)
        let sent = Self.start
        let soon = sent + .milliseconds(10)
        #expect(RemoteLayerAccessibilityPacing.wait(now: soon, resizeQuiet: nil, lastSent: sent) == sent + RemoteLayerAccessibilityPacing.interval)
        let later = sent + .milliseconds(300)
        #expect(RemoteLayerAccessibilityPacing.wait(now: later, resizeQuiet: nil, lastSent: sent) == nil)
    }

    @Test("a live resize holds it until the resize stops, whichever is later")
    func resize() {
        let sent = Self.start
        let now = sent + .milliseconds(10)
        let quiet = sent + .milliseconds(400)
        #expect(RemoteLayerAccessibilityPacing.wait(now: now, resizeQuiet: quiet, lastSent: sent) == quiet)
        let shortQuiet = sent + .milliseconds(100)
        #expect(RemoteLayerAccessibilityPacing.wait(now: now, resizeQuiet: shortQuiet, lastSent: sent) == sent + RemoteLayerAccessibilityPacing.interval)
    }
}
