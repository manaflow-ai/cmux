import AppKit
import os
import QuartzCore

/// The launch's first window layout pass, timed by view class (startup-under-100ms: that one `layoutIfNeeded` is about
/// 100 ms of a 120-workspace relaunch and no launch mark splits it). ``LayoutPassGuard/timingFirstPass(_:)`` keeps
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
    /// Classes ``LayoutPassGuard/timeOverrides(in:)`` looked at, and the `layout()` overrides it times until the pass ends.
    var looked: Set<ObjectIdentifier> = []
    var overrides: [(type: AnyClass, layout: IMP)] = []
}

extension LayoutPassGuard {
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
        firstPass.finished.removeAll()
        restoreOverrides()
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
    /// Arms ``beginFirstPassAttribution()`` again (tests: one process times many first passes).
    public func rearmFirstPassAttributionForTesting() { firstPass.attributed = false }
    #endif

    /// One view's finished `layout()` (`began`..`ended`), counted, and timed by class while the first pass is attributed.
    func laid(_ view: NSView, began: Double, ended: Double) {
        record(view)
        attribute(view, began: began, ended: ended)
    }

    /// Times each `layout()` that a class of `window`'s views overrides, until the first pass ends. The guard's own
    /// swizzle is on `-[NSView layout]`, which an override reaches through `super.layout()`: what the override does
    /// after that call (most of a cmux view's layout) read as time outside any view. One look per class; the
    /// replacement is per class (`class_replaceMethod`), which leaves every other class's method cache alone.
    func timeOverrides(in window: NSWindow) {
        guard firstPass.attributing, let root = window.contentView?.superview ?? window.contentView else { return }
        let selector = #selector(NSView.layout)
        var stack: [NSView] = [root]
        while let view = stack.popLast() {
            stack.append(contentsOf: view.subviews)
            var next: AnyClass? = object_getClass(view)
            while let type = next, type != NSView.self, firstPass.looked.insert(ObjectIdentifier(type)).inserted {
                next = class_getSuperclass(type)
                guard let method = class_getInstanceMethod(type, selector), method != class_getInstanceMethod(next, selector) else { continue }
                let original = method_getImplementation(method)
                firstPass.overrides.append((type, original))
                class_replaceMethod(type, selector, imp_implementationWithBlock(FirstPassLayoutTimer.timed(original, selector)), method_getTypeEncoding(method))
            }
        }
    }

    /// Puts back the overrides ``timeOverrides(in:)`` timed.
    private func restoreOverrides() {
        let selector = #selector(NSView.layout)
        for (type, layout) in firstPass.overrides {
            class_replaceMethod(type, selector, layout, class_getInstanceMethod(type, selector).flatMap(method_getTypeEncoding))
        }
        firstPass.overrides.removeAll()
        firstPass.looked.removeAll()
    }

    /// `began`..`ended` of one `layout()` of `view` in the attributed pass, less the layouts that ran inside it.
    fileprivate func attribute(_ view: NSView, began: Double, ended: Double) {
        guard firstPass.attributing else { return }
        var children = 0.0
        while let last = firstPass.finished.last, last.began >= began { children += last.seconds; firstPass.finished.removeLast() }
        firstPass.finished.append((began, ended - began))
        let type: AnyClass = Swift.type(of: view)
        let id = ObjectIdentifier(type)
        firstPass.seconds[id] = (type, (firstPass.seconds[id]?.seconds ?? 0) + max(0, ended - began - children))
    }
}

/// The block that times one class's `layout()` override for the attributed first pass, AppKit's way into the guard.
/// Built outside the main actor so the block carries no isolation check, as the guard's own swizzle is. It counts
/// nothing: the loop guard's count of the view is the `-[NSView layout]` below it.
private enum FirstPassLayoutTimer {
    typealias Layout = @convention(c) (NSView, Selector) -> Void

    nonisolated static func timed(_ original: IMP, _ selector: Selector) -> @convention(block) (NSView) -> Void {
        let layout = unsafeBitCast(original, to: Layout.self)
        return { view in
            guard Thread.isMainThread else { return layout(view, selector) }
            let began = CACurrentMediaTime()
            layout(view, selector)
            let ended = CACurrentMediaTime()
            MainActor.assumeIsolated { LayoutPassGuard.shared.attribute(view, began: began, ended: ended) } // main-proof: checked above
        }
    }
}
