public import AppKit
import os
import QuartzCore

/// The launch's first window layout pass, timed by view class.
/// ``LayoutPassGuard/timingFirstPass(in:includeOverrides:_:)`` keeps
/// `layout.<view class>`, each class's own `layout()` milliseconds (its subviews' layouts taken out), and
/// `layout.(outside view layout)`, the rest of the pass (constraints, display-cycle work), for
/// ``LayoutPassGuard/onFirstPass`` (the app hands it a ``LayoutPassTimes``, read from any thread). The app's launch-times row
/// keeps the slowest beside its binders, so any NIGHTLY's launch-tti run (`TTI-BINDERS`) names them.
/// The first pass's times, set once on the main thread and read from any (the launch-times row's writer).
public nonisolated final class LayoutPassTimes: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [String: Double]())
    public init() {}
    public func set(_ times: [String: Double]) { state.withLock { $0 = times } }
    public func times() -> [String: Double] { state.withLock { $0 } }
}

struct FirstPassTiming {
    var attributing = false
    var attributed = false
    /// Finished view layouts not yet claimed by a parent (post-order: a parent takes those that began after it).
    var finished: [(began: Double, seconds: Double)] = []
    var seconds: [ObjectIdentifier: (type: AnyClass, seconds: Double)] = [:]
}

extension LayoutPassGuard {
    /// Times the first window layout pass. A launch harness can include the full bodies of overrides in the
    /// window tree. Normal launches continue to time the base hook only.
    public func timingFirstPass(in window: NSWindow, includeOverrides: @autoclosure () -> Bool, _ pass: () -> Void) {
        guard isInstalled, !firstPass.attributed else { return pass() }
        firstPass.attributed = true
        let overrides = includeOverrides() ? wrapLayoutOverrides(in: window) : []
        firstPass.attributing = true
        let began = CACurrentMediaTime()
        pass()
        let elapsed = CACurrentMediaTime() - began
        for override in overrides.reversed() { override.restore() }
        endFirstPassAttribution(seconds: elapsed)
    }

    /// Ends the first pass's timing (`seconds`: the whole pass) and hands it to ``onFirstPass``.
    private func endFirstPassAttribution(seconds: Double) {
        firstPass.attributing = false
        firstPass.finished.removeAll()
        var times: [String: Double] = [:]
        var inViews = 0.0
        for entry in firstPass.seconds.values {
            inViews += entry.seconds
            times["layout." + String(String(describing: entry.type).prefix(80)), default: 0] += entry.seconds * 1_000
        }
        times["layout.(outside view layout)"] = max(0, seconds - inViews) * 1_000
        firstPass.seconds.removeAll()
        onFirstPass?(times)
    }

    #if DEBUG
    /// Arms first-pass timing again for tests.
    public func rearmFirstPassAttributionForTesting() { firstPass.attributed = false }
    #endif

    /// One view's finished `layout()` (`began`..`ended`), timed by class while the first pass is attributed.
    func attributeLayout(_ view: NSView, began: Double, ended: Double) {
        guard firstPass.attributing else { return }
        var children = 0.0
        while let last = firstPass.finished.last, last.began >= began { children += last.seconds; firstPass.finished.removeLast() }
        firstPass.finished.append((began, ended - began))
        let type: AnyClass = Swift.type(of: view)
        let id = ObjectIdentifier(type)
        firstPass.seconds[id] = (type, (firstPass.seconds[id]?.seconds ?? 0) + max(0, ended - began - children))
    }
}
