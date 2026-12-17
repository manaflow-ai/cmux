public import AppKit
import ObjectiveC

/// `debug.layout_counters` / `perf.layout_counters` `tracking_areas` (``TrackingAreaCounts``): "start" counts from zero,
/// "stop" ends counting, `reset` clears after the read. Answers the counts as Foundation values; nil in a build
/// without the counters (Release), which installs nothing.
public struct TrackingAreaProbe {
    public init() {}
    @MainActor public static func control(_ action: String?, reset: Bool) -> [String: Any]? {
        #if DEBUG || CMUX_BENCH_HOOKS
        let counts = LayoutPassGuard.shared.trackingAreas
        switch action {
        case "start": counts.start()
        case "stop": counts.stop()
        default: break
        }
        let report = counts.report()
        if reset { counts.reset() }
        return report
        #else
        return nil
        #endif
    }
}

#if DEBUG || CMUX_BENCH_HOOKS
/// Tracking-area churn per view class (DEV and bench builds), for the native 120 Hz bench
/// (scripts/cmux-next/native-120-bench.py; Leo 2026-12-15: "i also just really want us at 120hz!!!").
///
/// AppKit calls `updateTrackingAreas` on every view whose visible rect moves: each frame of a scroll, a live
/// resize or a divider drag. An override that removes and re-adds an `.inVisibleRect` area there (which AppKit
/// already keeps in sync) turns every such frame into allocations and tracking-area rebuilds on the main thread.
/// This counts, per view class: `updateTrackingAreas` calls (outermost only: an override's `super` call is the
/// same call), and `addTrackingArea:` / `removeTrackingArea:` calls, so a bench names the classes that churn.
///
/// Nothing is installed until the first ``start()``: then every `NSView` subclass that implements
/// `updateTrackingAreas` itself gets a counting wrapper (one walk of the class list, about 10 ms), and `NSView`'s
/// `addTrackingArea:` and `removeTrackingArea:` get one. While not counting, each wrapper costs one bool load.
/// Read through `debug.layout_counters` / `perf.layout_counters` (`tracking_areas`, ``TrackingAreaProbe``). The one
/// instance is ``LayoutPassGuard``'s, beside its per-class layout counts: the wrappers are process-wide.
@MainActor
public final class TrackingAreaCounts {
    public struct Count: Sendable, Equatable {
        public var updates = 0
        public var adds = 0
        public var removes = 0
    }

    public private(set) var isCounting = false
    public private(set) var isInstalled = false
    /// Classes whose own `updateTrackingAreas` got a wrapper (the classes that override it).
    public private(set) var wrappedClasses = 0
    private var counts: [ObjectIdentifier: (type: AnyClass, count: Count)] = [:]
    /// The subclasses below `NSView` with their own `updateTrackingAreas`.
    private var overriding: Set<ObjectIdentifier> = []
    /// The views whose `updateTrackingAreas` is running now, outermost first: a `super` call adds no count.
    private var running: [ObjectIdentifier] = []

    init() {}

    /// Counts from zero (installing the wrappers the first time).
    public func start() {
        install()
        counts.removeAll()
        isCounting = true
    }

    public func stop() { isCounting = false }

    public func reset() { counts.removeAll() }

    /// Per class, most churn first: `{class, updates, adds, removes}`; `overrides` when the class or an ancestor
    /// below `NSView` implements `updateTrackingAreas` (a class without one only runs `NSView`'s).
    public var byClass: [(viewClass: String, overrides: Bool, count: Count)] {
        counts.values.map { (String(reflecting: $0.type), overrides($0.type), $0.count) }
            .sorted { ($0.2.updates + $0.2.adds + $0.2.removes, $0.0) > ($1.2.updates + $1.2.adds + $1.2.removes, $1.0) }
    }

    private func overrides(_ type: AnyClass) -> Bool {
        var next: AnyClass? = type
        while let cls = next, cls != NSView.self {
            if overriding.contains(ObjectIdentifier(cls)) { return true }
            next = class_getSuperclass(cls)
        }
        return false
    }

    /// The `tracking_areas` report: counting state and per-class counts as Foundation values.
    public func report() -> [String: Any] {
        let rows = byClass
        return [
            "counting": isCounting, "installed": isInstalled, "wrapped_classes": wrappedClasses,
            "updates": rows.reduce(0) { $0 + $1.count.updates },
            "adds": rows.reduce(0) { $0 + $1.count.adds },
            "removes": rows.reduce(0) { $0 + $1.count.removes },
            "classes": rows.map { row -> [String: Any] in
                ["class": row.viewClass, "overrides": row.overrides, "updates": row.count.updates, "adds": row.count.adds,
                 "removes": row.count.removes]
            },
        ]
    }

    // MARK: Counting

    fileprivate func willUpdate(_ view: NSView) -> Bool {
        let id = ObjectIdentifier(view)
        if running.last == id { return false }
        running.append(id)
        if isCounting { bump(view) { $0.updates += 1 } }
        return true
    }

    fileprivate func didUpdate() { _ = running.popLast() }

    fileprivate func added(_ view: NSView) { if isCounting { bump(view) { $0.adds += 1 } } }
    fileprivate func removed(_ view: NSView) { if isCounting { bump(view) { $0.removes += 1 } } }

    private func bump(_ view: NSView, _ change: (inout Count) -> Void) {
        let type: AnyClass = Swift.type(of: view)
        let key = ObjectIdentifier(type)
        var entry = counts[key] ?? (type, Count())
        change(&entry.count)
        counts[key] = entry
    }

    // MARK: Install

    private typealias VoidIMP = @convention(c) (NSView, Selector) -> Void
    private typealias AreaIMP = @convention(c) (NSView, Selector, NSTrackingArea) -> Void

    private func install() {
        guard !isInstalled else { return }
        isInstalled = true
        Self.wrapArea(#selector(NSView.addTrackingArea(_:)), adding: true)
        Self.wrapArea(#selector(NSView.removeTrackingArea(_:)), adding: false)
        overriding = Self.wrapUpdateOverrides()
        wrappedClasses = overriding.count
    }

    /// Wraps `selector` (taking one tracking area) on `NSView` itself; subclasses that override it call `super`.
    private static func wrapArea(_ selector: Selector, adding: Bool) {
        guard let method = class_getInstanceMethod(NSView.self, selector) else { return }
        let original = unsafeBitCast(method_getImplementation(method), to: AreaIMP.self)
        method_setImplementation(method, imp_implementationWithBlock(areaBlock(original, selector, adding: adding)))
    }

    private nonisolated static func areaBlock(_ original: AreaIMP, _ selector: Selector,
                                              adding: Bool) -> @convention(block) (NSView, NSTrackingArea) -> Void {
        { view, area in
            if Thread.isMainThread {
                MainActor.assumeIsolated { // main-proof: checked
                    if adding { LayoutPassGuard.shared.trackingAreas.added(view) } else { LayoutPassGuard.shared.trackingAreas.removed(view) }
                }
            }
            original(view, selector, area)
        }
    }

    /// Every `NSView` subclass with its own `updateTrackingAreas`, `NSView` included, gets a counting wrapper: a
    /// subclass that never calls `super` is counted too. The class list is walked as raw pointers: turning a class
    /// into a Swift `AnyClass` initializes it with a message, and a root class such as `__NSGenericDeallocHandler`
    /// answers none (the app aborts). Only a class known to be a view becomes an `AnyClass`.
    private static func wrapUpdateOverrides() -> Set<ObjectIdentifier> {
        let selector = #selector(NSView.updateTrackingAreas)
        let runtime = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let superSymbol = dlsym(runtime, "class_getSuperclass"), let lookupSymbol = dlsym(runtime, "objc_getClass")
        else { return [] }
        let superclass = unsafeBitCast(superSymbol, to: (@convention(c) (UnsafeRawPointer) -> UnsafeRawPointer?).self)
        let lookup = unsafeBitCast(lookupSymbol, to: (@convention(c) (UnsafePointer<CChar>) -> UnsafeRawPointer?).self)
        // The runtime's own NSView pointer: a Swift metatype need not be the same bits as the class.
        guard let root = lookup("NSView") else { return [] }
        var classCount: UInt32 = 0
        guard let classes = objc_copyClassList(&classCount) else { return [] }
        let list = UnsafeRawPointer(classes)
        defer { free(UnsafeMutableRawPointer(mutating: list)) }
        var wrapped: Set<ObjectIdentifier> = []
        for index in 0..<Int(classCount) {
            let raw = list.load(fromByteOffset: index * MemoryLayout<UnsafeRawPointer>.stride, as: UnsafeRawPointer.self)
            var ancestor: UnsafeRawPointer? = raw
            var isView = false
            while let next = ancestor {
                if next == root { isView = true; break }
                ancestor = superclass(next)
            }
            guard isView else { continue }
            let cls = unsafeBitCast(raw, to: AnyClass.self)
            guard let method = ownMethod(cls, selector) else { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: VoidIMP.self)
            method_setImplementation(method, imp_implementationWithBlock(updateBlock(original, selector)))
            if raw != root { wrapped.insert(ObjectIdentifier(cls)) }
        }
        return wrapped
    }

    private static func ownMethod(_ cls: AnyClass, _ selector: Selector) -> Method? {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(cls, &count) else { return nil }
        defer { free(methods) }
        for index in 0..<Int(count) where method_getName(methods[index]) == selector { return methods[index] }
        return nil
    }

    private nonisolated static func updateBlock(_ original: VoidIMP, _ selector: Selector) -> @convention(block) (NSView) -> Void {
        { view in
            guard Thread.isMainThread else { return original(view, selector) }
            let outermost = MainActor.assumeIsolated { LayoutPassGuard.shared.trackingAreas.willUpdate(view) } // main-proof: checked
            original(view, selector)
            if outermost { MainActor.assumeIsolated { LayoutPassGuard.shared.trackingAreas.didUpdate() } } // main-proof: checked
        }
    }
}
#endif
