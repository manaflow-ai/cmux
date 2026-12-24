// DEBUG: what held the Metal Workspaces list's frames during a drag.
#if os(iOS) && DEBUG
@preconcurrency import CmuxMetalListCore
import Foundation
import QuartzCore
import os

/// The parity clips show the lifted row standing still for about 100 ms, one frame, then about 140 ms in the middle of
/// a drag (d6ef20ba, 6816e940), where the UIKit list's drag preview, moved by the render server, keeps going. For each
/// gap over 80 ms between drawn frames while a row is dragged, this logs (`dev.cmux.mobile`, `metal-hold`): the main
/// thread's busy stretches in the gap (from waking to its next wait, a blocked wait included), the host's drag work
/// that ran in it, and the next frame's own split (build, GPU and drawable waits, encode). A gap with no busy stretch
/// was not the main thread's.
@MainActor final class WorkspacesMetalDragHoldProbe {
    static let shared = WorkspacesMetalDragHoldProbe()

    private let log = Logger(subsystem: "dev.cmux.mobile", category: "metal-hold")
    private var observer: CFRunLoopObserver?
    private var wokeAt = 0.0
    private var busy: [(start: Double, end: Double)] = []
    private var spans: [(name: String, start: Double, ms: Double)] = []
    private var lastDrawn = 0.0
    private var dragging = false

    /// Watches the main run loop's wakes and waits, once.
    func install() {
        guard observer == nil else { return }
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated { self?.ran(activity, at: now) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        self.observer = observer
    }

    private func ran(_ activity: CFRunLoopActivity, at now: Double) {
        if activity == .afterWaiting {
            wokeAt = now
        } else if dragging, wokeAt > 0, now - wokeAt > 0.05 {
            busy.append((wokeAt, now))
            if busy.count > 32 { busy.removeFirst(busy.count - 32) }
        }
    }

    /// Times `body` while a row is dragged.
    func span<T>(_ name: String, _ body: () -> T) -> T {
        guard dragging else { return body() }
        let start = CACurrentMediaTime()
        let result = body()
        let ms = (CACurrentMediaTime() - start) * 1000
        if ms >= 1 {
            spans.append((name, start, ms))
            if spans.count > 256 { spans.removeFirst(spans.count - 256) }
        }
        return result
    }

    /// A frame was drawn: logs the gap before it when a drag lost frames.
    func drawn(steps: ListFrameSteps, cpuMs: Double, dragging isDragging: Bool) {
        let now = CACurrentMediaTime()
        let from = lastDrawn
        defer {
            lastDrawn = now
            dragging = isDragging
        }
        guard dragging || isDragging, from > 0, now - from > 0.08 else { return }
        let ms = { (time: Double) in Int(((time - from) * 1000).rounded()) }
        let held = busy.filter { $0.end > from && $0.start < now }.map { "\(ms($0.start))-\(ms($0.end))" }
        let inside = spans.filter { $0.start >= from && $0.start < now }
            .map { "\($0.name) \(Int($0.ms.rounded()))ms@\(ms($0.start))" }
        let split = steps.named.map { "\($0.0)=\(Int($0.1.rounded()))" }
        let line = "METAL-HOLD gap=\(ms(now))ms busy=[\(held.joined(separator: ","))] host=[\(inside.joined(separator: "; "))] "
            + "frame=\(Int(cpuMs.rounded()))ms \(split.joined(separator: " "))"
        log.notice("\(line, privacy: .public)")
    }
}
#endif

#if os(iOS)
extension WorkspacesMetalController {
    /// `body`, timed for `WorkspacesMetalDragHoldProbe` in DEBUG builds.
    func holdSpan<T>(_ name: String, _ body: () -> T) -> T {
        #if DEBUG
        WorkspacesMetalDragHoldProbe.shared.span(name, body)
        #else
        body()
        #endif
    }
}
#endif
