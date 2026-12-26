// DEBUG: what held the Metal Workspaces list's frames during a drag.
#if os(iOS) && DEBUG
import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import Foundation
import QuartzCore
import SwiftUI
import UIKit
import os

/// The parity clips show the lifted row standing still for about 100 ms, one frame, then about 140 ms in the middle of
/// a drag (d6ef20ba, 6816e940), where the UIKit list's drag preview, moved by the render server, keeps going. For each
/// gap over 80 ms between drawn frames while a row is dragged, this logs (`dev.cmux.mobile`, `metal-hold`): the main
/// thread's busy stretches in the gap (from waking to its next wait, a blocked wait included), the host's drag work
/// that ran in it, and the next frame's own split (build, GPU and drawable waits, encode). A gap with no busy stretch
/// was not the main thread's.
///
/// Both lists, by one measure: every main run loop turn over 80 ms while a row of either list is dragged logs
/// `MAIN-HOLD list=old|metal busy=N ms`, the UIKit list's once it registers (`watchOld`), so a run shows whether the
/// UIKit list's main thread is held at the same points of the same drags (load on the simulator's Mac) or the Metal
/// list's alone (its own work).
@MainActor final class WorkspacesMetalDragHoldProbe {
    static let shared = WorkspacesMetalDragHoldProbe()

    private let log = Logger(subsystem: "dev.cmux.mobile", category: "metal-hold")
    private var observer: CFRunLoopObserver?
    private var wokeAt = 0.0
    private var busy: [(start: Double, end: Double)] = []
    private var spans: [(name: String, start: Double, ms: Double)] = []
    private var lastDrawn = 0.0
    private var dragging = false
    private weak var oldList: UIView?
    /// The list that joined a window last (`shown`) and until when its main thread turns are logged.
    private var shownList = ""
    private var shownUntil = 0.0
    private var watching: Bool { dragging || CACurrentMediaTime() < max(shownUntil, gapUntil) }
    /// The frame-gap window after a list joins a window (`shown`): until when `GAP-` lines log.
    private var gapUntil = 0.0
    nonisolated private static let gapUntilAnyThread = OSAllocatedUnfairLock(initialState: 0.0)
    private var ticker: WorkspacesMetalGapTicker?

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
        let log = log
        ListRenderTracing.onEvent = { name in
            log.notice("GAP-EVENT \(name, privacy: .public) wall=\(Self.wall(CACurrentMediaTime()), privacy: .public)")
        }
    }

    /// A list left its window (the opened workspace's push ended): logged with its time, as `GAP-LEFT`.
    func left(_ list: String) {
        install()
        log.notice("GAP-LEFT list=\(list, privacy: .public) wall=\(Self.wall(CACurrentMediaTime()), privacy: .public)")
    }

    /// A pushed workspace page joined or left its window, or went away (`WorkspacesPageProbeMarker`), as `GAP-PAGE`.
    nonisolated static func page(_ step: String) {
        Logger(subsystem: "dev.cmux.mobile", category: "metal-hold")
            .notice("GAP-PAGE \(step, privacy: .public) wall=\(Self.wall(CACurrentMediaTime()), privacy: .public)")
    }

    /// The UIKit list's collection view: its drags' main thread turns are logged too.
    func watchOld(_ view: UICollectionView) {
        install()
        oldList = view
        watchTouches(view, list: "old")
    }

    /// Logs each touch's start, end and cancel on `view` (`GAP-PAGE touch-...`), recognizing nothing.
    func watchTouches(_ view: UIView, list: String) {
        guard !(view.gestureRecognizers ?? []).contains(where: { $0 is WorkspacesProbeTouchObserver }) else { return }
        view.addGestureRecognizer(WorkspacesProbeTouchObserver(list: list))
    }

    /// A list joined a window (its screen came back, as after the back from an opened workspace): for 2.5 s each main
    /// run loop turn over 80 ms logs `MAIN-HOLD list=old|metal phase=shown busy=N ms host=[...]`, with the host's
    /// timed steps in it. The parity run's select clip showed the Metal list's frames stop for 135 to 270 ms about
    /// 0.3 s after the back, the UIKit list's for about 100 ms; the bench's back alone did not (Metal 106 ms at most,
    /// old 157), so these lines say what the main thread did there in the UI test.
    func shown(_ list: String) {
        install()
        shownList = list
        let now = CACurrentMediaTime()
        shownUntil = now + 100_000
        openGapWindow(list, now: now)
    }

    // MARK: The frame-gap window

    /// How long after a list joins a window the `GAP-` lines log.
    nonisolated static let gapWindow = 100_000.0

    /// The select clip's back showed the Metal list's screen still for 117 then 133 ms about 0.8 s after the list
    /// came back (2977f00d, shimmer and spinner frozen mid-sweep, old's screen never still there). For `gapWindow`
    /// seconds after either list joins a window this logs, each with its wall-clock time (a recording's clock):
    /// - `GAP-TURN`: a main run loop turn over 16 ms, with the host's timed steps in it;
    /// - `GAP-TICK`: a display link tick over 20 ms after the last (the main thread or the display held it);
    /// - `GAP-FRAME`: each Metal frame drawn: its start, encode, GPU scheduled, start, end and completion, the drawable
    ///   wait, whether it presented in the main thread's transaction, and the glyphs rasterized for it.
    private func openGapWindow(_ list: String, now: Double) {
        gapUntil = now + Self.gapWindow
        Self.gapUntilAnyThread.withLock { $0 = now + Self.gapWindow }
        log.notice("GAP-SHOWN list=\(list, privacy: .public) wall=\(Self.wall(now), privacy: .public)")
        if ListRenderTracing.onFrame == nil {
            let log = log
            ListRenderTracing.onFrame = { trace in
                guard CACurrentMediaTime() < Self.gapUntilAnyThread.withLock({ $0 }) else { return }
                let ms = { (time: Double) in time > 0 ? String(Int(((time - trace.started) * 1000).rounded())) : "-" }
                let line = "GAP-FRAME s=\(trace.serial) wall=\(Self.wall(trace.started)) enc=+\(ms(trace.encoded)) "
                    + "sched=+\(ms(trace.scheduled)) present=+\(ms(trace.presentCalled)) "
                    + "gpu=+\(ms(trace.gpuStart))..+\(ms(trace.gpuEnd)) done=+\(ms(trace.completed)) "
                    + "fw=\(Int(trace.inFlightWaitMs.rounded())) dw=\(Int(trace.drawableWaitMs.rounded())) "
                    + "tx=\(trace.inTransaction ? 1 : 0) glyphs=\(trace.rasterized) gen=\(trace.atlasGeneration)"
                log.notice("\(line, privacy: .public)")
            }
        }
        if ticker == nil {
            let ticker = WorkspacesMetalGapTicker { [weak self] gapMs, at in
                guard let self else { return false }
                guard at < self.gapUntil else { return false }
                if gapMs > 20 {
                    self.log.notice("GAP-TICK list=\(self.shownList, privacy: .public) gap=\(Int(gapMs.rounded()))ms wall=\(Self.wall(at), privacy: .public)")
                }
                return true
            }
            self.ticker = ticker
            ticker.onStop = { [weak self] in self?.ticker = nil }
        }
    }

    private var lastSweepState = ""

    /// The Metal list placed its shimmers and spinners over a frame: in the gap window, logs `GAP-SWEEP` when their
    /// state changes: how many, how many hidden or out of a window, and each sweep animation's identity (a new one
    /// is a restarted sweep) and the band's position the render server shows now.
    func placed(shimmers: [ShimmerHighlightView], spinners: Int) {
        guard CACurrentMediaTime() < gapUntil else { return }
        let sweeps = shimmers.map { view -> String in
            let band = view.subviews.first?.layer.mask
            let sweep = band?.animation(forKey: "sweep").map { String(UInt(bitPattern: ObjectIdentifier($0).hashValue) % 100_000) } ?? "none"
            let shown = view.isHidden || view.window == nil ? "hidden" : "shown"
            return "\(shown):\(sweep)"
        }.sorted()
        let state = "shimmers=\(shimmers.count) spinners=\(spinners) [\(sweeps.joined(separator: ","))]"
        guard state != lastSweepState else { return }
        lastSweepState = state
        let x = shimmers.compactMap { $0.subviews.first?.layer.mask?.presentation()?.position.x }.map { Int($0) }
        log.notice("GAP-SWEEP \(state, privacy: .public) bandX=\(x.description, privacy: .public) wall=\(Self.wall(CACurrentMediaTime()), privacy: .public)")
    }

    /// `media` (a `CACurrentMediaTime`) as wall-clock seconds, to the millisecond.
    nonisolated static func wall(_ media: Double) -> String {
        String(format: "%.3f", Date().timeIntervalSince1970 - (CACurrentMediaTime() - media))
    }

    private func ran(_ activity: CFRunLoopActivity, at now: Double) {
        if activity == .afterWaiting {
            wokeAt = now
            return
        }
        guard wokeAt > 0 else { return }
        let turn = now - wokeAt
        if now < gapUntil, turn > 0.016 {
            let woke = wokeAt
            let inside = spans.filter { $0.start >= woke && $0.start < now }
                .map { "\($0.name) \(Int($0.ms.rounded()))ms@\(Int((($0.start - woke) * 1000).rounded()))" }
            let line = "GAP-TURN list=\(shownList) ms=\(Int((turn * 1000).rounded())) wall=\(Self.wall(woke)) "
                + "host=[\(inside.joined(separator: "; "))]"
            log.notice("\(line, privacy: .public)")
        }
        if dragging, turn > 0.05 {
            busy.append((wokeAt, now))
            if busy.count > 32 { busy.removeFirst(busy.count - 32) }
        }
        guard turn > 0.08 else { return }
        let oldDrags = (oldList as? UICollectionView)?.hasActiveDrag == true
        if dragging || oldDrags {
            let line = "MAIN-HOLD list=\(oldDrags ? "old" : "metal") busy=\(Int((turn * 1000).rounded()))ms"
            log.notice("\(line, privacy: .public)")
        } else if now < shownUntil {
            let woke = wokeAt
            let inside = spans.filter { $0.start >= woke && $0.start < now }
                .map { "\($0.name) \(Int($0.ms.rounded()))ms@\(Int((($0.start - woke) * 1000).rounded()))" }
            let line = "MAIN-HOLD list=\(shownList) phase=shown busy=\(Int((turn * 1000).rounded()))ms "
                + "host=[\(inside.joined(separator: "; "))]"
            log.notice("\(line, privacy: .public)")
        }
    }

    /// Times `body` while a row is dragged, or just after a list joined a window (`shown`).
    func span<T>(_ name: String, _ body: () -> T) -> T {
        guard watching else { return body() }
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

#if os(iOS) && DEBUG
/// DEBUG: a pushed workspace page's marker for `WorkspacesMetalDragHoldProbe`: logs when the page joins and leaves its
/// window and when it goes away, so a recording's pop lines up with the page's teardown.
public struct WorkspacesPageProbeMarker: UIViewRepresentable {
    public init() {}

    public func makeUIView(context: Context) -> MarkerView { MarkerView() }
    public func updateUIView(_ view: MarkerView, context: Context) {}

    public final class MarkerView: UIView {
        override public func didMoveToWindow() {
            super.didMoveToWindow()
            WorkspacesMetalDragHoldProbe.page(window == nil ? "left" : "joined")
        }

        deinit { WorkspacesMetalDragHoldProbe.page("gone") }
    }
}

/// A display link for `WorkspacesMetalDragHoldProbe`'s frame-gap window: each tick reports the gap since the last
/// (ms) and its time; it stops when `tick` returns false.
@MainActor final class WorkspacesMetalGapTicker: NSObject {
    private var link: CADisplayLink?
    private var last = 0.0
    private let tick: (Double, Double) -> Bool
    var onStop: (() -> Void)?

    init(tick: @escaping (Double, Double) -> Bool) {
        self.tick = tick
        super.init()
        let link = CADisplayLink(target: self, selector: #selector(ticked(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func ticked(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let gap = last > 0 ? (now - last) * 1000 : 0
        last = now
        guard tick(gap, now) else {
            link.invalidate()
            self.link = nil
            onStop?()
            return
        }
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

import UIKit.UIGestureRecognizerSubclass

/// A recognizer that recognizes nothing and never prevents another: logs the touches it sees, with their times.
final class WorkspacesProbeTouchObserver: UIGestureRecognizer {
    private let list: String
    init(list: String) {
        self.list = list
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        WorkspacesMetalDragHoldProbe.page("touch-down list=\(list) y=\(Int(touches.first?.location(in: view).y ?? -1))")
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        WorkspacesMetalDragHoldProbe.page("touch-up list=\(list)")
        state = .failed
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        WorkspacesMetalDragHoldProbe.page("touch-cancel list=\(list)")
        state = .failed
    }
    override func reset() {
        WorkspacesMetalDragHoldProbe.page("touch-reset list=\(list)")
    }
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
}
#endif
