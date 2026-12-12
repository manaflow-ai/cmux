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
        let signal = RemoteLayerFrameSignal { count += 1 }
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
        let signal = RemoteLayerFrameSignal { count += 1 }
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
        let signal = RemoteLayerFrameSignal { count += 1 }
        _ = CFRunLoopRunInMode(.defaultMode, 0.25, false)  // nothing due: one wait of a quarter second (15 frames)
        #expect(count >= 1)
        #expect(count <= 3)  // once per wake: the test runner may wake the main thread once or twice
        withExtendedLifetime(signal) {}
    }

    @Test("stops when released")
    func stopsWhenReleased() {
        var count = 0
        var signal: RemoteLayerFrameSignal? = RemoteLayerFrameSignal { count += 1 }
        Self.waitingPass(.default)
        let before = count
        #expect(before >= 1)
        withExtendedLifetime(signal) {}
        signal = nil
        Self.waitingPass(.default)
        #expect(count == before)
    }
}
