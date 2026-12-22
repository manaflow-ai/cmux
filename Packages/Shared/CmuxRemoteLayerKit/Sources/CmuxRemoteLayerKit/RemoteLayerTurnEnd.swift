import Foundation

/// Runs `body` once at the end of the main run loop's current turn, however often ``schedule()`` is called in it.
@MainActor
final class RemoteLayerTurnEnd {
    private let body: @MainActor () -> Void
    private var queued = false

    init(_ body: @escaping @MainActor () -> Void) { self.body = body }

    func schedule() {
        guard !queued else { return }
        queued = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            // main-proof: blocks performed on RunLoop.main run on the main thread
            MainActor.assumeIsolated { self?.ended() }
        }
    }

    func cancel() { queued = false }

    private func ended() {
        guard queued else { return }
        queued = false
        body()
    }
}
