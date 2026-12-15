#if os(macOS)
import CoreGraphics
import Dispatch
import os

/// Whether this login session's screen is locked, answered from the last read and never asked of the window server
/// on the caller's thread. `CGSessionCopyCurrentDictionary` is a mach round trip to the window server, and Update When
/// Idle asked it on the main thread once a second while a staged update waited: Sentry's NEXT Nightly
/// `MainThreadStall`s of 2026-12-03 (`SLSessionCopyCurrentDictionary < UpdateIdleGate.screenLocked <
/// UpdateIdleGate.hold`, 340-670 ms with the main thread idle in `mach_msg`).
///
/// Each ask answers the last read (nil before the first lands: unknown, never evidence of away) and starts a fresh
/// read off the caller unless one is already running, so the answer is one ask behind (a second, for the gate). The
/// owner keeps one instance (``UpdateIdleGate``); there is no shared instance and no observer.
public final class ScreenLockWatch: Sendable {
    private struct State {
        var locked: Bool?
        var reading = false
    }

    // Lock carve-out: asked on main once a second, written by the one read in flight. O(1) sections.
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let read: @Sendable () -> Bool?
    private let schedule: @Sendable (@escaping @Sendable () -> Void) -> Void

    /// - Parameters:
    ///   - read: the session read (the window server's by default).
    ///   - schedule: where the read runs (a utility queue; tests hold it).
    public init(read: @escaping @Sendable () -> Bool? = ScreenLockWatch.readSession,
                schedule: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = ScreenLockWatch.onUtilityQueue) {
        self.read = read
        self.schedule = schedule
    }

    /// The screen lock as last read; nil until the first read lands. Starts the next read off the caller.
    public var locked: Bool? {
        let (answer, start) = state.withLock { state -> (Bool?, Bool) in
            let start = !state.reading
            state.reading = true
            return (state.locked, start)
        }
        if start {
            schedule { [self] in
                let value = read()
                state.withLock { state in
                    state.locked = value
                    state.reading = false
                }
            }
        }
        return answer
    }

    /// Runs `work` on a utility queue: the default `schedule` (a default argument names only public symbols, and
    /// `Dispatch` is imported internally).
    @Sendable public static func onUtilityQueue(_ work: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .utility).async(execute: work)
    }

    /// `CGSSessionScreenIsLocked` in the current session's dictionary (an unlocked session omits the key: false); nil
    /// when the session cannot be read.
    @Sendable public static func readSession() -> Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}
#endif
