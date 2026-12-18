import Foundation

/// Defers creation of a cold page until the frame that reveals its workspace has committed.
@MainActor
public struct DeferredVisiblePage {
    public init() {}
    public static func schedule<Key: Hashable>(
        key: Key,
        isEligible: @escaping @MainActor () -> Bool,
        isVisible: @escaping @MainActor () -> Bool,
        isParked: @escaping @MainActor () -> Bool,
        insert: @escaping @MainActor (Key) -> Bool,
        remove: @escaping @MainActor (Key) -> Void,
        show: @escaping @MainActor () -> Void
    ) -> Bool {
        // The initial call must only claim a page while its workspace is still parked. The
        // callback intentionally checks visibility separately, so unparked is the show condition.
        // A parked workspace is off screen by design. Eligibility therefore cannot use the
        // reveal callback's on-screen predicate or the initial claim is unreachable.
        guard isEligible(), isParked() else { return false }
        guard insert(key) else { return true }
        func showAfterVisibleFrame() {
            guard isVisible() else { remove(key); return }
            guard isParked() else { remove(key); show(); return }
            AfterFrameCommit().run { showAfterVisibleFrame() }
        }
        AfterFrameCommit().run { showAfterVisibleFrame() }
        return true
    }
}
