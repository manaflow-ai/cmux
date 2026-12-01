public import AppKit
import os
import QuartzCore

/// The launch's first window layout pass, timed by view class (startup-under-100ms: that one `layoutIfNeeded` is about
/// 100 ms of a 120-workspace relaunch and no launch mark splits it). ``LayoutPassGuard/timingFirstPass(_:)`` keeps
/// `layout.<view class>`, each class's own `layout()` milliseconds (its subviews' layouts taken out), and
/// `layout.(outside view layout)`, the rest of the pass (constraints, display-cycle work), for
/// ``LayoutPassGuard/firstPassTimes()`` (any thread) and ``LayoutPassGuard/onFirstPass``. The app's launch-times row
/// keeps the slowest beside its binders, so any NIGHTLY's launch-tti run (`TTI-BINDERS`) names them.
struct FirstPassTiming {
    var attributing = false
    var attributed = false
    /// Child layout seconds of each view layout in progress while attributing (exclusive times).
    var childSeconds: [Double] = []
    var seconds: [ObjectIdentifier: (type: AnyClass, seconds: Double)] = [:]
}

extension LayoutPassGuard {
    private nonisolated static let firstPassStore = OSAllocatedUnfairLock(initialState: [String: Double]())

    /// The launch's first window layout pass by view class, in milliseconds (empty until it ran), from any thread.
    public nonisolated static func firstPassTimes() -> [String: Double] { firstPassStore.withLock { $0 } }

    /// Runs `pass` (a window's `layoutIfNeeded`), timing it by view class when it is the launch's first one and the
    /// guard is installed.
    public func timingFirstPass(_ pass: () -> Void) {
        guard isInstalled, beginFirstPassAttribution() else { return pass() }
        let began = CACurrentMediaTime()
        pass()
        endFirstPassAttribution(seconds: CACurrentMediaTime() - began)
    }

    /// Starts timing view layouts by class for the launch's first window layout pass; false after the first.
    public func beginFirstPassAttribution() -> Bool {
        guard !firstPass.attributed else { return false }
        firstPass.attributed = true
        firstPass.attributing = true
        return true
    }

    /// Ends the first pass's timing (`seconds`: the whole pass) and hands it to ``onFirstPass``.
    public func endFirstPassAttribution(seconds: Double) {
        firstPass.attributing = false
        firstPass.childSeconds.removeAll()
        var times: [String: Double] = [:]
        var inViews = 0.0
        for entry in firstPass.seconds.values {
            inViews += entry.seconds
            times["layout." + String(String(describing: entry.type).prefix(80)), default: 0] += entry.seconds * 1_000
        }
        times["layout.(outside view layout)"] = max(0, seconds - inViews) * 1_000
        firstPass.seconds.removeAll()
        Self.firstPassStore.withLock { $0 = times }
        onFirstPass?(times)
    }

    #if DEBUG
    /// Arms ``beginFirstPassAttribution()`` again (tests: one process times many first passes).
    public func rearmFirstPassAttributionForTesting() { firstPass.attributed = false }
    #endif

    /// One view's `layout()` (`run`), counted, and timed while the first pass is attributed.
    func laying(_ view: NSView, _ run: () -> Void) {
        guard firstPass.attributing else { run(); record(view); return }
        firstPass.childSeconds.append(0)
        let began = CACurrentMediaTime()
        run()
        record(view)
        guard let children = firstPass.childSeconds.popLast() else { return }
        let total = CACurrentMediaTime() - began
        if !firstPass.childSeconds.isEmpty { firstPass.childSeconds[firstPass.childSeconds.count - 1] += total }
        let type: AnyClass = Swift.type(of: view)
        let own = max(0, total - children)
        let id = ObjectIdentifier(type)
        firstPass.seconds[id] = (type, (firstPass.seconds[id]?.seconds ?? 0) + own)
    }
}
