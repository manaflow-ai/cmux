// PROBE (scratch, not for merge): with CMUX_PROBE_TIMELINE=1, a timeline around drags and drops in both lists.
#if os(iOS)
@preconcurrency import CmuxMetalList
import Foundation
import QuartzCore
import UIKit
import os

@MainActor final class ProbeTimeline: NSObject {
    static let shared = ProbeTimeline()
    nonisolated static let logger = Logger(subsystem: "dev.cmux.mobile", category: "probe-timeline")
    private var installed = false
    private var link: CADisplayLink?
    private var lastTick = 0.0
    private var woke = 0.0
    private weak var old: UICollectionView?
    private var offsetObservation: NSKeyValueObservation?

    nonisolated static func note(_ line: String) { logger.notice("\(line, privacy: .public)") }

    func installIfAsked() {
        guard !installed, ProcessInfo.processInfo.environment["CMUX_PROBE_TIMELINE"] == "1" else { return }
        installed = true
        ListTimelineProbe.log = { line in ProbeTimeline.note(line) }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated { ProbeTimeline.shared.ran(activity, now) }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        Self.note("PROBE-TIMELINE installed t=\(CACurrentMediaTime())")
    }

    func watchOld(_ view: UICollectionView) {
        installIfAsked()
        guard installed, old !== view else { return }
        old = view
        offsetObservation = view.observe(\.contentOffset, options: [.new]) { view, _ in
            MainActor.assumeIsolated {
                guard view.hasActiveDrag else { return }
                ProbeTimeline.note("OLD-OFFSET y=\(Int(view.contentOffset.y)) t=\(CACurrentMediaTime())")
            }
        }
    }

    @objc private func tick(_ link: CADisplayLink) {
        if lastTick > 0, link.timestamp - lastTick > 0.025 {
            Self.note("TICK-GAP gap=\(Int(((link.timestamp - lastTick) * 1000).rounded()))ms t=\(link.timestamp) now=\(CACurrentMediaTime())")
        }
        lastTick = link.timestamp
    }

    private func ran(_ activity: CFRunLoopActivity, _ now: Double) {
        if activity == .afterWaiting {
            woke = now
            return
        }
        guard woke > 0, now - woke > 0.02 else { return }
        Self.note("MAIN-TURN ms=\(Int(((now - woke) * 1000).rounded())) start=\(woke)")
    }
}
#endif

#if os(iOS)
/// PROBE (scratch, not for merge): the list's slow-build lines into the bench's own log.
public enum ProbeBenchGap {
    @MainActor public static func forward(_ sink: @escaping @MainActor (String) -> Void) {
        ListTimelineProbe.log = { line in
            guard line.hasPrefix("LISTBENCH-") else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { sink(line) }
            } else {
                DispatchQueue.main.async { sink(line) }
            }
        }
    }
}
#endif
