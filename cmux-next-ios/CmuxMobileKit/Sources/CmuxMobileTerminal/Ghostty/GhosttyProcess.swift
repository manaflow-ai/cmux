#if os(iOS)
import Foundation
import GhosttyNextKit

/// libghostty's process state (`ghostty_init`) is global and not idempotent: a second call
/// replaces the allocator and logging state under live apps. Every libghostty app in this
/// process (the cmux terminal and the engine's terminal) initializes through here, once.
public enum GhosttyProcess {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var status: Int32?

    /// `ghostty_init`'s result, from the first call in this process.
    public static func initialize() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        if let status { return status }
        let result = ghostty_init(UInt(CommandLine.argc), CommandLine.unsafeArgv)
        status = result
        return result
    }

    public static func ensureInitialized() -> Bool {
        initialize() == GHOSTTY_SUCCESS
    }
}
#endif
