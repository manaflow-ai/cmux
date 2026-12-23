import CoreFoundation
import Testing

/// Scratch only: a stop of the main run loop that comes after the nested loop it was for has ended, as AppKit's after
/// a button press can. Expected: the process ends with status 0, no summary, and tests unfinished.
@MainActor @Suite("Scratch late stop")
struct LateStopScratchTests {
    @Test func aLateStopEndsTheRunner() async throws {
        _ = ExitTrace.on
        try await Task.sleep(for: .milliseconds(1200))
        print("LATE-STOP now")
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { CFRunLoopStop(CFRunLoopGetMain()) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        try await Task.sleep(for: .seconds(2))
        print("LATE-STOP survived")
    }
}
