import Foundation

/// Defers creation of a cold page until the frame that reveals its workspace has committed.
@MainActor
public enum DeferredVisiblePage {
    public static func schedule<Key: Hashable>(
        key: Key,
        isVisible: @escaping @MainActor () -> Bool,
        isParked: @escaping @MainActor () -> Bool,
        insert: @escaping @MainActor (Key) -> Bool,
        remove: @escaping @MainActor (Key) -> Void,
        show: @escaping @MainActor () -> Void
    ) -> Bool {
        guard isVisible() else { return false }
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
