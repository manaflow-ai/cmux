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

    @Test("an idle run loop signals once before it sleeps, not on every frame while asleep")
    func idleSleepsQuietly() {
        let keepAlive = Timer(timeInterval: 3600, repeats: false) { _ in }
        RunLoop.main.add(keepAlive, forMode: .default)
        defer { keepAlive.invalidate() }
        var count = 0
        let signal = RemoteLayerFrameSignal(interval: { 0 }) { count += 1 }
        // Nothing due: one wait of a quarter second (15 frames). It signals once before each sleep, so every wake of
        // the main thread adds one; other suites' main-actor work, run in parallel, wakes it at times. A signal on
        // every frame would give 15 or more in every pass; the quietest of a few passes tells them apart.
        var quietest = Int.max
        for _ in 0..<8 where quietest > 3 {
            count = 0
            _ = CFRunLoopRunInMode(.defaultMode, 0.25, false)
            #expect(count >= 1)
            quietest = min(quietest, count)
        }
        #expect(quietest <= 3)  // once per wake: the test runner may wake the main thread once or twice
        withExtendedLifetime(signal) {}
    }

    @Test("at most once per interval, and once at its end for the passes inside it")
    func cappedWithATrailingSignal() {
        var clock = 100.0
        var count = 0
        let signal = RemoteLayerFrameSignal(interval: { 0.1 }, now: { clock }) { count += 1 }
        signal.passEnded()
        #expect(count == 1)
        #expect(!signal.trailingScheduled)
        for time in [100.03, 100.06] {  // a drag's passes inside the interval
            clock = time
            signal.passEnded()
        }
        #expect(count == 1)
        #expect(signal.trailingScheduled)
        clock = 100.099  // the trailing timer fires, a hair early by this clock; its pass signals all the same
        signal.intervalEnded()
        signal.passEnded()
        #expect(count == 2)
        #expect(!signal.trailingScheduled)  // nothing left to wake the run loop: an idle helper stays quiet
    }

    @Test("the trailing timer really fires on the main run loop, and its pass signals")
    func trailingWakesTheRunLoop() {
        let keepAlive = Timer(timeInterval: 3600, repeats: false) { _ in }
        RunLoop.main.add(keepAlive, forMode: .default)
        defer { keepAlive.invalidate() }
        var count = 0
        let signal = RemoteLayerFrameSignal(interval: { 0.1 }) { count += 1 }
        signal.passEnded()
        signal.passEnded()  // inside the interval: no run loop ran between the two
        #expect(count == 1)
        #expect(signal.trailingScheduled)
        let deadline = Date(timeIntervalSinceNow: 5)
        while signal.trailingScheduled || count < 2, Date() < deadline { _ = CFRunLoopRunInMode(.defaultMode, 0.05, true) }
        #expect(!signal.trailingScheduled)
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
