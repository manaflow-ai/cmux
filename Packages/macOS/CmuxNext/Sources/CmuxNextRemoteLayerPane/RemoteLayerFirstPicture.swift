import CmuxNextWakeups
import Foundation

/// When a helper's picture first shows in its pane: once the helper drew the size the pane has now, not when its
/// context arrives.
///
/// A helper runs at a size of its own until cmux's `hello` reaches it, which waits for the pane's view to be in a
/// window with a size (a tab opened unselected says hello when the person first shows it). A context that arrives
/// before the helper's `resized` for that size still holds the helper's own size: shown at once, the pane had a small
/// picture in a corner for the frames the helper took to lay out and draw the pane's size (4 frames of a map helper,
/// 2026-12-17). So the context is held, the pane still starting, until a `resized` of the size cmux sent last.
///
/// A helper that never answers a size (one written without the SDK that sends no `resized`) shows after ``wait``.
@MainActor
final class RemoteLayerFirstPicture {
    /// How long a held context waits for the helper's `resized` of the pane's size, from the later of the context and
    /// the first size sent. The slowest first draw of a size measured is 67 ms (a map helper, 2026-12-17).
    static let wait: Duration = .milliseconds(500)

    /// The picture of context `id` shows now (0: the helper has none).
    var onShow: (UInt32) -> Void = { _ in }
    /// The context the helper sent that is not shown yet (0: none).
    private(set) var held: UInt32 = 0
    /// A context of this run is shown: later ones (the helper made its window again) show as they come.
    private(set) var shown = false
    /// Pictures shown because ``wait`` passed, not for a `resized` of the pane's size (`remoteLayer.state`).
    private(set) var timedOut = 0
    /// The size cmux sent the helper last (`hello`, then each `geometry`), nil before `hello`.
    private var wanted: CGSize?
    /// The size the helper drew last (`resized`).
    private var drawn: CGSize?
    private var waiting = false
    private let timer: DemandTimer

    init(clock: any Clock<Duration>) {
        timer = DemandTimer(owner: "remote-layer.first-picture", clock: clock)
    }

    /// A new run of the helper, or its end: nothing is held or expected.
    func reset() {
        timer.cancel()
        (held, shown, waiting, wanted, drawn) = (0, false, false, nil, nil)
    }

    /// cmux sent the helper the pane's size.
    func sent(width: Double, height: Double) {
        wanted = CGSize(width: width, height: height)
        check()
    }

    /// The helper drew a size (`resized`, sent after its commit).
    func drew(width: Double, height: Double) {
        drawn = CGSize(width: width, height: height)
        check()
    }

    /// The helper named its context (`context`).
    func context(_ id: UInt32) {
        guard id != 0, !shown else {
            // No picture: nothing to hold. One of this run already shows: the pane's size is drawn in step from now on.
            held = 0
            if id == 0 { (shown, waiting) = (false, false); timer.cancel() }
            onShow(id)
            return
        }
        held = id
        check()
    }

    private func check() {
        guard held != 0, !shown, let wanted else { return }
        if let drawn, abs(drawn.width - wanted.width) < 0.5, abs(drawn.height - wanted.height) < 0.5 { return show() }
        guard !waiting else { return }
        waiting = true
        timer.schedule(after: Self.wait) { @MainActor [weak self] in
            guard let self, self.waiting, self.held != 0 else { return }
            self.timedOut += 1
            self.show()
        }
    }

    private func show() {
        let id = held
        timer.cancel()
        (held, shown, waiting) = (0, true, false)
        onShow(id)
    }
}
