import AppKit
import Testing
@testable import CmuxRemoteLayerKit

@Suite("Frame signal")
@MainActor
struct RemoteLayerFrameSignalTests {
    /// One pass of the main run loop in `mode` that waits: a timer due in 1 ms, the pass held open 50 ms.
    static func waitingPass(_ mode: RunLoop.Mode) {
        let timer = Timer(timeInterval: 0.001, repeats: false) { _ in }
        RunLoop.main.add(timer, forMode: mode)
        _ = RunLoop.main.run(mode: mode, before: Date(timeIntervalSinceNow: 0.05))
        timer.invalidate()
    }

    @Test("signals after a pass that waits, in the default mode and in a tracking loop's")
    func signalsBeforeWaiting() {
        // AppKit makes event tracking a common mode when its application starts; a test process may have none yet.
        CFRunLoopAddCommonMode(CFRunLoopGetMain(), CFRunLoopMode(RunLoop.Mode.eventTracking.rawValue as CFString))
        var count = 0
        let signal = RemoteLayerFrameSignal(interval: { 0 }) { count += 1 }
        Self.waitingPass(.default)
        #expect(count >= 1)
        let afterDefault = count
        Self.waitingPass(.eventTracking)  // a slider following the pointer
        #expect(count > afterDefault)
        withExtendedLifetime(signal) {}
    }

    @Test("a pass that does not wait signals nothing, so sending from it cannot spin the run loop")
    func pollsSignalNothing() {
        // A timer far off keeps the mode from being empty, so the run loop really runs it.
        let keepAlive = Timer(timeInterval: 3600, repeats: false) { _ in }
        RunLoop.main.add(keepAlive, forMode: .default)
        defer { keepAlive.invalidate() }
        var count = 0
        let signal = RemoteLayerFrameSignal(interval: { 0 }) { count += 1 }
        for _ in 0..<20 { _ = CFRunLoopRunInMode(.defaultMode, 0, false) }
        #expect(count == 0)
        withExtendedLifetime(signal) {}
    }

    /// A run loop mode of the test's own: the timers of the panes other suites have open, in the common modes, do not
    /// wake it, so what a pass counts is the test's.
    struct OwnMode {
        let mode = RunLoop.Mode("cmux.frame-signal-test.\(UUID().uuidString)")
        private let keepAlive = Timer(timeInterval: 3600, repeats: false) { _ in }

        init() { RunLoop.main.add(keepAlive, forMode: mode) }
        func end() { keepAlive.invalidate() }
        /// Runs the main run loop in it for `seconds`, or to the first timer it handles.
        func run(_ seconds: TimeInterval, once: Bool = false) {
            _ = CFRunLoopRunInMode(CFRunLoopMode(mode.rawValue as CFString), seconds, once)
        }
    }

    @Test("an idle run loop signals once before it sleeps, not on every frame while asleep")
    func idleSleepsQuietly() {
        let own = OwnMode()
        defer { own.end() }
        var count = 0
        let signal = RemoteLayerFrameSignal(clock: RemoteLayerFrameClock(mode: own.mode), interval: { 0 }) { count += 1 }
        // Nothing due: one wait of a quarter second (15 frames). It signals once before each sleep, so every wake of
        // the main thread adds one, and other threads wake it at times, in any mode. A signal on every frame would
        // give 15 or more in every wait; the quietest of a few tells them apart.
        var quietest = Int.max
        for _ in 0..<8 where quietest > 3 {
            count = 0
            own.run(0.25)
            #expect(count >= 1)
            quietest = min(quietest, count)
        }
        #expect(quietest <= 3)
        withExtendedLifetime(signal) {}
    }

    /// 2026-12-22: each pane's timer woke the run loop inside the other's interval, which set the other's timer, and so
    /// on, for good, from the first drag or keystroke on. Stepped by hand from wake to wake, so only the panes' own
    /// wakes count.
    @Test("a helper with two panes sleeps after a burst, on screens of one rate and of two",
          arguments: [[60, 60], [120, 120], [60, 120]])
    func twoPanesSleepAfterABurst(hertz: [Int]) {
        var clock = 100.0
        let panes = RemoteLayerFrameClock(now: { clock })
        var signals: [RemoteLayerFrameSignal] = []
        for rate in hertz {
            let interval = 1 / TimeInterval(rate)
            signals.append(RemoteLayerFrameSignal(clock: panes, interval: { interval }) {})
            panes.passEnded()  // the panes open a few milliseconds apart
            clock += 0.004
        }
        for _ in 0..<20 {  // a drag's passes
            clock += 0.003
            panes.passEnded()
        }
        #expect(panes.nextWake != nil)  // the burst's last commit is owed
        var wakes = 0
        while let next = panes.nextWake, wakes < 100 {
            wakes += 1
            clock = next
            panes.timerFired()
            panes.passEnded()
        }
        #expect(wakes <= hertz.count)  // at most the last signal of each
        withExtendedLifetime(signals) {}
    }

    @Test("the pass the timer woke signals for every pane that owes nothing, so none sets the timer again")
    func timerPassLeavesNothingOwed() {
        var clock = 100.0
        let frames = RemoteLayerFrameClock(now: { clock })
        var first = 0, second = 0
        let one = RemoteLayerFrameSignal(clock: frames, interval: { 0.1 }) { first += 1 }
        frames.passEnded()
        clock = 100.05
        let two = RemoteLayerFrameSignal(clock: frames, interval: { 0.1 }) { second += 1 }
        frames.passEnded()
        #expect(first == 1)
        #expect(second == 1)
        #expect(frames.nextWake != nil)  // for the first pane, at 100.1
        clock = 100.1
        frames.timerFired()
        frames.passEnded()
        #expect(first == 2)
        #expect(second == 2)
        #expect(frames.nextWake == nil)
        withExtendedLifetime((one, two)) {}
    }

    @Test("a pane on a slower screen keeps its own rate while a faster one's timer fires")
    func slowerPaneKeepsItsRate() {
        var clock = 100.0
        let frames = RemoteLayerFrameClock(now: { clock })
        var slow = 0, fast = 0
        let one = RemoteLayerFrameSignal(clock: frames, interval: { 0.1 }) { slow += 1 }
        let two = RemoteLayerFrameSignal(clock: frames, interval: { 0.04 }) { fast += 1 }
        frames.passEnded()
        clock = 100.01
        frames.passEnded()  // both owe one: at 100.1 and at 100.04
        clock = 100.04
        frames.timerFired()
        frames.passEnded()
        #expect(slow == 1)
        #expect(fast == 2)
        #expect(frames.nextWake != nil)
        clock = 100.1
        frames.timerFired()
        frames.passEnded()
        #expect(slow == 2)
        #expect(fast == 3)
        #expect(frames.nextWake == nil)
        withExtendedLifetime((one, two)) {}
    }

    @Test("the panes of one helper share its clock")
    func panesShareTheHelpersClock() {
        let helper = RemoteLayerHelper(name: "Test", view: NSView())
        let panes = (0..<2).map { _ in RemoteLayerSurface(view: NSView()) }
        for pane in panes {
            pane.linkHelper = helper
            pane.pause(false)
            #expect(pane.frameSignal?.clock === helper.frameClock)
        }
        for pane in panes { pane.close() }
    }

    @Test("at most once per interval, and once at its end for the passes inside it")
    func cappedWithATrailingSignal() {
        var clock = 100.0
        let frames = RemoteLayerFrameClock(now: { clock })
        var count = 0
        let signal = RemoteLayerFrameSignal(clock: frames, interval: { 0.1 }) { count += 1 }
        frames.passEnded()
        #expect(count == 1)
        #expect(frames.nextWake == nil)
        for time in [100.03, 100.06] {  // a drag's passes inside the interval
            clock = time
            frames.passEnded()
        }
        #expect(count == 1)
        #expect(frames.nextWake != nil)
        clock = 100.099  // the trailing timer fires, a hair early by this clock; its pass signals all the same
        frames.timerFired()
        frames.passEnded()
        #expect(count == 2)
        #expect(frames.nextWake == nil)  // nothing left to wake the run loop: an idle helper stays quiet
        withExtendedLifetime(signal) {}
    }

    @Test("the trailing timer really fires on the main run loop, and its pass signals")
    func trailingWakesTheRunLoop() {
        let keepAlive = Timer(timeInterval: 3600, repeats: false) { _ in }
        RunLoop.main.add(keepAlive, forMode: .default)
        defer { keepAlive.invalidate() }
        var count = 0
        let frames = RemoteLayerFrameClock()
        let signal = RemoteLayerFrameSignal(clock: frames, interval: { 0.1 }) { count += 1 }
        frames.passEnded()
        frames.passEnded()  // inside the interval: no run loop ran between the two
        #expect(count == 1)
        #expect(frames.nextWake != nil)
        let deadline = Date(timeIntervalSinceNow: 5)
        while frames.nextWake != nil || count < 2, Date() < deadline { _ = CFRunLoopRunInMode(.defaultMode, 0.05, true) }
        #expect(frames.nextWake == nil)
        #expect(count >= 2)
        withExtendedLifetime(signal) {}
    }

    @Test("stops when released")
    func stopsWhenReleased() {
        var count = 0
        var signal: RemoteLayerFrameSignal? = RemoteLayerFrameSignal(interval: { 0 }) { count += 1 }
        Self.waitingPass(.default)
        let before = count
        #expect(before >= 1)
        withExtendedLifetime(signal) {}
        signal = nil
        Self.waitingPass(.default)
        #expect(count == before)
    }
}
