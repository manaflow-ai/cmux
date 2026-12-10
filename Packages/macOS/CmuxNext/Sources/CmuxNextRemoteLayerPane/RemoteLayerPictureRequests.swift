import AppKit
import CmuxNextWakeups
import CmuxRemoteLayerWire

/// A session's screenshots waiting for the helper's picture (``RemoteLayerMessage/SnapshotRequest`` answered by
/// ``RemoteLayerMessage/Picture``), each with a deadline: a helper that never answers leaves the screenshot without it.
@MainActor
final class RemoteLayerPictureRequests {
    private let clock: any Clock<Duration>
    private var waiters: [UInt64: CheckedContinuation<CGImage?, Never>] = [:]
    private var timers: [UInt64: DemandTimer] = [:]
    private var lastID: UInt64 = 0

    init(clock: any Clock<Duration>) {
        self.clock = clock
    }

    /// Sends a request through `send` (false: not sent) and waits for its picture, at most `timeout`.
    func request(timeout: Duration, send: (UInt64) -> Bool) async -> CGImage? {
        lastID += 1
        let id = lastID
        guard send(id) else { return nil }
        return await withCheckedContinuation { continuation in
            waiters[id] = continuation
            let timer = DemandTimer(owner: "remote-layer.picture", clock: clock)
            timers[id] = timer
            timer.schedule(after: timeout) { @MainActor [weak self] in self?.finish(id, nil) }
        }
    }

    /// The helper's answer: its PNG decoded (an empty or broken one is no picture).
    func answered(_ picture: RemoteLayerMessage.Picture) {
        finish(picture.id, Data(base64Encoded: picture.png).flatMap { NSBitmapImageRep(data: $0)?.cgImage })
    }

    /// The helper is gone: no picture comes for any request.
    func failAll() {
        for id in Array(waiters.keys) { finish(id, nil) }
    }

    private func finish(_ id: UInt64, _ image: CGImage?) {
        timers.removeValue(forKey: id)?.cancel()
        waiters.removeValue(forKey: id)?.resume(returning: image)
    }
}
