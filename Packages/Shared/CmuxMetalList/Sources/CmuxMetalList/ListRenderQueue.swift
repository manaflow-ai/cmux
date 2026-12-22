import Foundation
import QuartzCore

/// Draws a surface's frames on a serial queue of its own (`ListSurface.rendersOffMain`): building the quads, encoding,
/// waiting for a drawable, committing and presenting, which cost the Mac sidebar's main thread 0.5 to 2.3 ms a frame
/// (n500 collapse on cmux19: 290 samples over 124 frames in `ListRenderer.draw`, of them build and emit 104, encode 86,
/// `nextDrawable` 49, commit 30). The main thread only makes the frame (`ListLayoutEngine.frame(at:)`) and hands it
/// over.
///
/// At most one frame is drawn and one waits: a frame handed over while one waits replaces it (counted in
/// `framesDropped`), so a slow frame never builds a backlog and what is drawn next is always the newest.
///
/// The renderer is touched only on `queue` from the moment the surface makes this, so `sync` is how the main thread
/// reaches it (an offscreen render). Nothing on `queue` waits for the main thread, so `sync` cannot deadlock.
final class ListRenderQueue: @unchecked Sendable {
    private let renderer: ListRenderer
    let queue = DispatchQueue(label: "com.cmux.metal-list.render", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: (job: ListRenderJob, layer: CAMetalLayer)?
    private var draining = false
    private var dropped = 0
    private var drawn = 0
    private var lastQuads = 0
    private var lastTime = 0.0
    private var lost = 0
    /// A frame the renderer could not draw (no drawable): called on the render queue, once per such frame.
    var onLost: (@Sendable (ListRenderJob) -> Void)?

    init(renderer: ListRenderer) { self.renderer = renderer }

    /// Hands a frame over to be drawn after the one being drawn, replacing one that waits.
    func submit(_ job: ListRenderJob, layer: CAMetalLayer) {
        lock.lock()
        if pending != nil { dropped += 1 }
        pending = (job, layer)
        let starts = !draining
        draining = true
        lock.unlock()
        if starts { queue.async { self.drain() } }
    }

    private func drain() {
        while let next = take() {
            let cpu = ListPresentLog.threadCPUNanos()
            let shown = renderer.draw(next.job, layer: next.layer)
            if let cpu, let now = ListPresentLog.threadCPUNanos() { renderer.presents.renderCpu(ms: Double(now &- cpu) / 1_000_000) }
            let quads = renderer.quads.count
            lock.lock()
            if !shown { lost += 1 }
            drawn += 1
            lastQuads = quads
            lastTime = next.job.frame.time
            lock.unlock()
            if !shown { onLost?(next.job) }
        }
    }

    private func take() -> (job: ListRenderJob, layer: CAMetalLayer)? {
        lock.lock()
        defer { lock.unlock() }
        guard let next = pending else {
            draining = false
            return nil
        }
        pending = nil
        return next
    }

    /// Runs `body` on the queue after every frame handed over so far, and returns its result.
    func sync<T>(_ body: () -> T) -> T { queue.sync(execute: body) }

    /// Waits until every frame handed over so far is drawn (a live resize draws in the same pass).
    func waitUntilIdle() { queue.sync {} }

    /// Frames replaced before they were drawn.
    var framesDropped: Int {
        lock.lock()
        defer { lock.unlock() }
        return dropped
    }

    /// The time of the last frame drawn (`ListFrame.time`): the newest handed over, once the queue is idle.
    var lastFrameTime: Double {
        lock.lock()
        defer { lock.unlock() }
        return lastTime
    }

    /// Frames the queue took and could not draw (no drawable to draw into).
    var framesLost: Int {
        lock.lock()
        defer { lock.unlock() }
        return lost
    }

    /// Frames the queue took to draw (one with no drawable to draw into counts too).
    var framesDrawn: Int {
        lock.lock()
        defer { lock.unlock() }
        return drawn
    }

    /// The quads of the last frame drawn (the bench's `quadsP95`, a frame late).
    var quadCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return lastQuads
    }
}
