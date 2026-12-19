import AppKit
import CmuxNextWakeups
import CmuxRemoteLayerWire

/// A session's screenshots waiting for the helper's picture (``RemoteLayerMessage/SnapshotRequest`` answered by
/// ``RemoteLayerMessage/Picture``), with a deadline: a helper that never answers leaves the screenshot without it.
/// One request is in flight at a time, and screenshots that come while it is share its answer.
@MainActor
final class RemoteLayerPictureRequests {
    private let clock: any Clock<Duration>
    private var pending: (id: UInt64, waiters: [CheckedContinuation<CGImage?, Never>], timer: DemandTimer)?
    private var lastID: UInt64 = 0
    /// The last answer (nil: none came) for ``reuseWindow`` after it: a window recording (several screenshots a second)
    /// asks the helper at most four times a second, and a helper that gives none does not hold up every frame.
    private var last: CGImage??
    private let reuse: DemandTimer
    /// Counts answers kept, so a reuse timer that fired for an older one leaves a newer one alone.
    private var kept: UInt64 = 0
    static let reuseWindow: Duration = .milliseconds(250)

    init(clock: any Clock<Duration>) {
        self.clock = clock
        reuse = DemandTimer(owner: "remote-layer.picture-reuse", clock: clock)
    }

    /// Sends a request through `send` (false: not sent) and waits for its picture, at most `timeout`.
    func request(timeout: Duration, send: (UInt64) -> Bool) async -> CGImage? {
        if let last { return last }
        if pending == nil {
            lastID += 1
            guard send(lastID) else { return nil }
            let id = lastID, timer = DemandTimer(owner: "remote-layer.picture", clock: clock)
            pending = (id, [], timer)
            timer.schedule(after: timeout) { @MainActor [weak self] in self?.finish(id, nil) }
        }
        return await withCheckedContinuation { pending?.waiters.append($0) }
    }

    /// The most a picture's PNG may take: the SDK keeps its pictures under 3 MiB of base64, so under this.
    static let maxBytes = 3 * 1024 * 1024

    /// The helper's answer: its PNG, of at most `maxPixels` (the pane's size in pixels) and ``maxBytes``, decoded by the
    /// PNG decoder alone (``RemoteLayerPNG``). Anything else (empty, broken, larger, another format) is no picture.
    func answered(_ picture: RemoteLayerMessage.Picture, maxPixels: (width: Int, height: Int)) {
        let png = RemoteLayerPNG(base64: picture.png, maxBytes: Self.maxBytes, maxWidth: maxPixels.width, maxHeight: maxPixels.height)
        finish(picture.id, png?.decode()?.image)
    }

    /// The pane's size changed: the last picture no longer fits it.
    func forget() {
        last = nil
        kept += 1
        reuse.cancel()
    }

    /// The helper is gone: no picture comes for any request.
    func failAll() {
        forget()
        if let pending { finish(pending.id, nil, keep: false) }
    }

    private func finish(_ id: UInt64, _ image: CGImage?, keep: Bool = true) {
        guard let current = pending, current.id == id else { return }  // late, or never asked
        pending = nil
        current.timer.cancel()
        if keep {
            last = .some(image)
            kept += 1
            let generation = kept
            reuse.schedule(after: Self.reuseWindow) { @MainActor [weak self] in
                if self?.kept == generation { self?.last = nil }
            }
        }
        current.waiters.forEach { $0.resume(returning: image) }
    }
}
