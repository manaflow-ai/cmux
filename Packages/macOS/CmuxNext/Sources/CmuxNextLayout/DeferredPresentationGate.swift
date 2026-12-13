/// Holds a reference for a presentation that must wait for authoritative state.
///
/// The owner stores the presented object strongly. This gate only keeps a weak reference so it
/// cannot extend the lifetime of a controller that was closed before the wait completed.
@MainActor
final class DeferredPresentationGate {
    private weak var object: AnyObject?
    var isDeferred = false

    func hold(_ object: AnyObject) {
        self.object = object
        isDeferred = true
    }

    func take() -> AnyObject? {
        defer { object = nil; isDeferred = false }
        return object
    }

    func clear(_ object: AnyObject) {
        guard self.object === object else { return }
        self.object = nil
        isDeferred = false
    }
}
