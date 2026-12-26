import Foundation

// What Apple's Foundation and `os` give this target that the Linux toolchain does not: the package
// job builds Core and its tests on Linux (scripts/ci/swift-linux-targets.txt lists them), so a call
// written against an Apple-only API needs its stand-in here rather than taking the target off Linux.

#if !canImport(Darwin)
extension String {
    /// The String Catalog lookup Core's text uses (`String(localized:defaultValue:bundle:)`). Linux
    /// Foundation has no catalog lookup, so this reads the bundle's `.strings` tables and otherwise
    /// returns the English default, the text a Linux test sees.
    init(localized key: String, defaultValue: String, bundle: Bundle) {
        self = bundle.localizedString(forKey: key, value: defaultValue, table: nil)
    }
}
#endif

#if !canImport(os)
/// `os.OSAllocatedUnfairLock`'s shape over `NSLock`, for the state ``ConversationTranscriptCache``
/// shares between the main actor and its write queue.
final class OSAllocatedUnfairLock<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    init(initialState: State) {
        state = initialState
    }

    func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }

    func withLockUnchecked<R>(_ body: (inout State) throws -> R) rethrows -> R {
        try withLock(body)
    }
}
#endif
