#if canImport(AppKit)
import AppKit
@testable import CmuxNextCompat
import Foundation
import Testing

/// cmux's sounds load and play on ``SoundLane``, never the main thread: `NSSound.play()` held it for 491 ms
/// (https://github.com/manaflow-ai/cmux/issues/79960).
@Suite(.serialized)
struct SoundLaneTests {
    /// What the loads saw, from the lane.
    private final class Loads: Sendable {
        let onMain = Mutex<[Bool]>([])
    }

    @MainActor @Test func aSoundAskedForOnTheMainThreadLoadsOffIt() async {
        let loads = Loads()
        let key = "test." + UUID().uuidString
        SoundLane.play(key, volume: 0) {
            loads.onMain.withLock { $0.append(pthread_main_np() != 0) }
            return nil
        }
        SoundLane.play(key, volume: 0) {
            loads.onMain.withLock { $0.append(pthread_main_np() != 0) }
            return nil
        }
        await SoundLane.drained()
        // A load that gives nil keeps nothing, so the second play loads again; neither on the main thread.
        #expect(loads.onMain.withLock { $0 } == [false, false])
        SoundLane.forget(key)
    }

    @MainActor @Test func aKeptSoundLoadsOnceAndAFreshOneEachTime() async {
        let loads = Loads()
        let kept = "test.kept." + UUID().uuidString, fresh = "test.fresh." + UUID().uuidString
        let make: @Sendable () -> NSSound? = {
            loads.onMain.withLock { $0.append(pthread_main_np() != 0) }
            return NSSound(named: "Pop")?.copy() as? NSSound
        }
        SoundLane.play(kept, volume: 0, load: make)
        SoundLane.play(kept, volume: 0, load: make)
        await SoundLane.drained()
        let keptLoads = loads.onMain.withLock { $0.count }
        SoundLane.play(fresh, volume: 0, fresh: true, load: make)
        SoundLane.play(fresh, volume: 0, fresh: true, load: make)
        await SoundLane.drained()
        #expect(loads.onMain.withLock { $0.count } - keptLoads == 2)
        #expect(!loads.onMain.withLock { $0.contains(true) })
        // A machine without the system sound loads it on each play; one with it loads it once.
        #expect(keptLoads == (NSSound(named: "Pop") == nil ? 2 : 1))
        for key in [kept, fresh] { SoundLane.stop(key); SoundLane.forget(key) }
        await SoundLane.drained()
    }
}
#endif
