// DEBUG: what held the Metal Workspaces list's frames during a drag.
#if os(iOS) && DEBUG
@preconcurrency import CmuxMetalListCore
import Foundation
import QuartzCore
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
    private var watching: Bool { dragging || CACurrentMediaTime() < shownUntil }
    /// When the Metal list's held row began to show its press (`holding`), 0 when none is held.
    private var heldSince = 0.0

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

    /// The UIKit list's collection view: its drags' main thread turns are logged too.
    func watchOld(_ view: UICollectionView) {
        install()
        oldList = view
    }

    /// A list joined a window (its screen came back, as after the back from an opened workspace): for 2.5 s each main
    /// run loop turn over 80 ms logs `MAIN-HOLD list=old|metal phase=shown busy=N ms host=[...]`, with the host's
    /// timed steps in it. The parity run's select clip showed the Metal list's frames stop for 135 to 270 ms about
    /// 0.3 s after the back, the UIKit list's for about 100 ms; the bench's back alone did not (Metal 106 ms at most,
    /// old 157), so these lines say what the main thread did there in the UI test.
    func shown(_ list: String) {
        install()
        shownList = list
        shownUntil = CACurrentMediaTime() + 2.5
    }

    private func ran(_ activity: CFRunLoopActivity, at now: Double) {
        if activity == .afterWaiting {
            wokeAt = now
            return
        }
        guard wokeAt > 0 else { return }
        let turn = now - wokeAt
        if heldSince > 0, turn > 0.03 {
            let woke = wokeAt
            let inside = spans.filter { $0.start >= woke && $0.start < now }
                .map { "\($0.name) \(Int($0.ms.rounded()))ms@\(Int((($0.start - woke) * 1000).rounded()))" }
            let line = "MAIN-HOLD list=metal phase=hold busy=\(Int((turn * 1000).rounded()))ms "
                + "at=\(Int(((wokeAt - heldSince) * 1000).rounded()))ms host=[\(inside.joined(separator: "; "))]"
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

    /// A finger holds a Metal row, its press showing, until the row lifts, its menu shows or the finger lets go
    /// (`WorkspacesMetalController.menuHold`): each main run loop turn over 30 ms in that time logs
    /// `MAIN-HOLD list=metal phase=hold busy=N ms at=+N ms` (from the press). The work there (the press's frame, the
    /// menu's highlight preview) comes before the system's drag lift; a hold at fed7918e whose move came before its
    /// lift neither lifted the row nor showed its menu.
    func holding(_ on: Bool) {
        install()
        heldSince = on ? CACurrentMediaTime() : 0
    }

    /// A timed step that already ran (the list's frames and offscreen row passes, `ListSurface.onTimed`), kept whatever
    /// is watched: a hold's first turn draws the row's images before the hold is known.
    func record(_ name: String, start: Double, ms: Double) {
        // Each row image the list made or stood in for, and how: `rows waited` is a pass the main thread waited for.
        if name.hasPrefix("rows") || name.hasPrefix("preview") || name.hasPrefix("lift") {
            let line = "ROW-IMAGE \(name) ms=\(String(format: "%.1f", ms)) held=\(heldSince > 0)"
            log.notice("\(line, privacy: .public)")
        }
        guard ms >= 1 else { return }
        spans.append((name, start, ms))
        if spans.count > 256 { spans.removeFirst(spans.count - 256) }
    }

    /// Times `body` (kept as `record` does).
    func timed<T>(_ name: String, _ body: () -> T) -> T {
        let start = CACurrentMediaTime()
        let result = body()
        record(name, start: start, ms: (CACurrentMediaTime() - start) * 1000)
        return result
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
