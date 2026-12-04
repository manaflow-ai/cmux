#if os(macOS)
import CoreGraphics
import Foundation
import os

/// Whether this login session's screen is locked, kept from the system's lock and unlock announcements instead of
/// asked of the window server at each read. `CGSessionCopyCurrentDictionary` is a mach round trip to the window
/// server (a bootstrap look-up first), and Update When Idle asked it on the main thread once a second while a staged
/// update waited: Sentry's NEXT Nightly `MainThreadStall`s of 2026-12-03 (`SLSessionCopyCurrentDictionary <
/// UpdateIdleGate.screenLocked < UpdateIdleGate.hold`, 340-670 ms with the main thread idle in `mach_msg`).
///
/// The first read starts the watch and answers nil (unknown, never evidence of away); the session is read once, off
/// the caller's thread, and `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked` keep the value after that. The
/// announcements are heard through Core Foundation with `.deliverImmediately`, so an inactive app (the usual case
/// while the screen locks) hears them at once rather than when it is next activated.
public final class ScreenLockWatch: Sendable {
    /// The app's one watch.
    public static let shared = ScreenLockWatch(read: ScreenLockWatch.readSession, listens: true)

    private struct State {
        var locked: Bool?
        var started = false
        /// An announcement landed: the first session read, which may finish later, no longer overwrites it.
        var heard = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let read: @Sendable () -> Bool?
    private let schedule: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let listens: Bool

    /// - Parameters:
    ///   - read: the session read (the window server's); run once, through `schedule`.
    ///   - schedule: where the read runs (a utility queue; tests hold it).
    ///   - listens: registers for the system's lock announcements (the shared watch; tests call ``heard(locked:)``).
    init(read: @escaping @Sendable () -> Bool?,
         schedule: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) },
         listens: Bool = false) {
        self.read = read
        self.schedule = schedule
        self.listens = listens
    }

    /// The screen lock as last read or announced; nil until the first read lands. Never asks the window server on
    /// the calling thread.
    public var locked: Bool? {
        let first = state.withLock { state -> Bool in
            defer { state.started = true }
            return !state.started
        }
        if first { start() }
        return state.withLock { $0.locked }
    }

    /// Registers for the announcements and reads the session once, both off the caller's thread (each is a round
    /// trip to a system daemon). The registration comes first, so a lock between the two is heard.
    private func start() {
        schedule { [self] in
            if listens {
                let center = CFNotificationCenterGetDistributedCenter()
                let observer = Unmanaged.passUnretained(self).toOpaque()
                for name in [Self.lockedName, Self.unlockedName] {
                    CFNotificationCenterAddObserver(center, observer, screenLockAnnounced, name as CFString, nil, .deliverImmediately)
                }
            }
            let session = read()
            state.withLock { state in
                if !state.heard { state.locked = session }
            }
        }
    }

    /// An announcement: the lock now, kept over the first session read whenever that lands.
    func heard(locked: Bool) {
        state.withLock { state in
            state.locked = locked
            state.heard = true
        }
    }

    static let lockedName = "com.apple.screenIsLocked"
    static let unlockedName = "com.apple.screenIsUnlocked"

    /// `CGSSessionScreenIsLocked` in the current session's dictionary (an unlocked session omits the key: false); nil
    /// when the session cannot be read.
    @Sendable static func readSession() -> Bool? {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return nil }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}

/// The Core Foundation callback (any thread): the observer is the shared watch, which lives for the process.
nonisolated private func screenLockAnnounced(_ center: CFNotificationCenter?, _ observer: UnsafeMutableRawPointer?,
                                             _ name: CFNotificationName?, _ object: UnsafeRawPointer?, _ userInfo: CFDictionary?) {
    guard let observer, let raw = name?.rawValue else { return }
    let name = raw as String
    let watch = Unmanaged<ScreenLockWatch>.fromOpaque(observer).takeUnretainedValue()
    if name == ScreenLockWatch.lockedName {
        watch.heard(locked: true)
    } else if name == ScreenLockWatch.unlockedName {
        watch.heard(locked: false)
    }
}
#endif
