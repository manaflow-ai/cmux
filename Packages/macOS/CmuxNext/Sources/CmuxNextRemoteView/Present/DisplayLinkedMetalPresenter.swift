import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import Metal
import QuartzCore

/// Variant C, the app pane's (Leo, 2026-12-15: "i think we should still pursue this. just because."): the same
/// `CAMetalLayer` and YUV shader as B, but each present is paced by a `CAMetalDisplayLink` on the layer's own
/// display. Every refresh the link hands over a drawable about one frame before it goes on the glass; the
/// presenter draws the newest decoded frame into it, and when none is waiting yet it keeps the drawable until
/// ``latchMargin`` before the refresh's deadline, so a frame that lands inside the refresh still makes it.
/// Display sync stays on, so a present is never held past the refresh it was drawn for, and a burst of frames
/// collapses to one draw per refresh. The link runs on its own thread (never the main thread) and pauses after
/// ``idleRefreshes`` refreshes with no frame; the next frame resumes it.
@MainActor
final class DisplayLinkedMetalPresenter: RemoteFramePresenter {
    let kind = RemotePresenterKind.displayLinked
    private let metalLayer = CAMetalLayer()
    var layer: CALayer { metalLayer }
    var onFrameSize: ((CGSize) -> Void)?
    private nonisolated let pacer: Pacer
    private var frameSize: CGSize = .zero

    /// How long before the refresh's deadline a draw must start to make it (the GPU's YUV pass is well under
    /// 1 ms at 4K on Apple silicon; the rest is the window server's).
    nonisolated static let latchMargin = 0.0015
    /// Refreshes with no new frame before the link pauses (about a quarter second at 120 Hz).
    nonisolated static let idleRefreshes = 30

    init?() {
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.maximumDrawableCount = 3
        metalLayer.displaySyncEnabled = true
        metalLayer.isOpaque = true
        metalLayer.presentsWithTransaction = false
        metalLayer.actions = RemoteLayerActions.none
        guard let renderer = MetalYUVRenderer(layer: metalLayer) else { return nil }
        pacer = Pacer(layer: metalLayer, renderer: renderer)
        // Only a changed size hops to the main actor (none per frame at 120 Hz).
        pacer.onSize = { [weak self] size in MainDelivery().run { self?.reportSize(size) } }
    }

    deinit {
        pacer.stop()
    }

    nonisolated func present(_ frame: RemoteDecodedFrame) {
        pacer.post(frame)
    }

    nonisolated var discardedFrames: Int { pacer.mailbox.discardedCount }

    func setBackingScale(_ scale: CGFloat) {
        metalLayer.contentsScale = scale
    }

    private func reportSize(_ size: CGSize) {
        guard size != frameSize else { return }
        frameSize = size
        onFrameSize?(size)
    }

    /// The link, its thread and the latch. Everything the link callback touches runs on the link's thread,
    /// except the mailbox (locked) and the wake semaphore.
    // `runLoop` is written once before `init` returns (it waits for it); `onSize` is set once before the first frame.
    // crash-allow: link, idle and paused are touched only on the link's own thread; the mailbox is locked
    nonisolated final class Pacer: NSObject, CAMetalDisplayLinkDelegate, @unchecked Sendable {
        let mailbox = LatestFrameMailbox<RemoteDecodedFrame>()
        private let renderer: MetalYUVRenderer
        private let layer: CAMetalLayer
        private let wake = DispatchSemaphore(value: 0)
        private var link: CAMetalDisplayLink?
        private var runLoop: CFRunLoop?
        private let started = DispatchSemaphore(value: 0)
        private var idle = 0
        private var paused = true
        var onSize: (@Sendable (CGSize) -> Void)?

        init(layer: CAMetalLayer, renderer: MetalYUVRenderer) {
            self.layer = layer
            self.renderer = renderer
            super.init()
            let thread = Thread { [weak self] in self?.runLinkThread() }
            thread.name = "cmux.remote-view.display-link"
            thread.qualityOfService = .userInteractive
            thread.start()
            // Bounded by the new thread's first lines (make the link, publish its run loop), a
            // few microseconds; the presenter is made once per pane.
            started.blockingWait()
        }

        private func runLinkThread() {
            let link = CAMetalDisplayLink(metalLayer: layer)
            link.delegate = self
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
            // One frame: the drawable comes as late as the link allows, so the newest frame is latched.
            link.preferredFrameLatency = 1
            link.isPaused = true
            link.add(to: .current, forMode: .default)
            // A port keeps the run loop running while the link is paused (a run loop with no live source returns
            // at once, and the blocks that resume the link would never run).
            RunLoop.current.add(NSMachPort(), forMode: .default)
            self.link = link
            runLoop = CFRunLoopGetCurrent()
            started.signal()
            CFRunLoopRun()
        }

        /// Stores the frame and resumes the link when it sleeps; wakes a callback waiting for a frame.
        func post(_ frame: RemoteDecodedFrame) {
            if mailbox.post(frame) { perform { [self] in resume() } }
            wake.signal()
        }

        func stop() {
            perform { [self] in
                link?.invalidate()
                link = nil
                CFRunLoopStop(CFRunLoopGetCurrent())
            }
        }

        private func perform(_ block: @escaping () -> Void) {
            guard let runLoop else { return }
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue, block)
            CFRunLoopWakeUp(runLoop)
        }

        private func resume() {
            idle = 0
            guard paused else { return }
            paused = false
            link?.isPaused = false
        }

        func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
            // Drain stale wakes: a frame posted before this refresh is already in the mailbox.
            while wake.blockingWait(timeout: .now()) == .success {}
            var frame = mailbox.take()
            if frame == nil {
                // Latch: keep the drawable until just before the deadline for a frame that lands this refresh.
                let left = update.targetTimestamp - CACurrentMediaTime() - DisplayLinkedMetalPresenter.latchMargin
                // On the link's own thread, never the main thread: bounded by the refresh's deadline.
                if left > 0, wake.blockingWait(timeout: .now() + left) == .success { frame = mailbox.take() }
            }
            guard let frame else {
                idle += 1
                if idle >= DisplayLinkedMetalPresenter.idleRefreshes {
                    paused = true
                    link.isPaused = true
                }
                return
            }
            idle = 0
            // The renderer's state lives on its queue; this thread waits for one YUV draw's encode there.
            let outcome = renderer.queue.blockingSync { () -> (rendered: Bool, changedSize: CGSize?) in
                // A new size takes effect on the next drawable: this one is the old size.
                if renderer.prepareLayer(for: frame) { return (false, nil) }
                return renderer.renderFrame(frame, into: update.drawable)
            }
            guard outcome.rendered else {
                // Draw it on the next refresh instead (unless a newer frame replaces it first).
                if mailbox.post(frame) { resume() }
                return
            }
            if let size = outcome.changedSize { onSize?(size) }
        }
    }
}
