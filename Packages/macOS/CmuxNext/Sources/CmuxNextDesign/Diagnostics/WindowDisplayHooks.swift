#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
import CoreFoundation
import ObjectiveC
import QuartzCore

/// The AppKit and Core Animation hooks ``WindowDisplayPasses`` counts with. Each calls the original and tells the
/// counter on the main thread: AppKit displays windows, views and their layers there, and a call on any other
/// thread passes through uncounted. The blocks are built outside the main actor so they carry no isolation check.
@MainActor
enum WindowDisplayHooks {
    typealias Unhook = (method: Method, original: IMP)

    /// For the process's life: `-[NSWindow displayIfNeeded]`, and where the main thread's transaction ends. Core
    /// Animation commits it from its observer of the main run loop's wait and exit (order 2,000,000): the observer
    /// made here runs after that one. A `CATransaction.flush()` by hand commits at once.
    static func install(_ counts: WindowDisplayPasses) -> CFRunLoopObserver? {
        let display = #selector(NSWindow.displayIfNeeded)
        if let method = class_getInstanceMethod(NSWindow.self, display) {
            let original = unsafeBitCast(method_getImplementation(method), to: Display.self)
            method_setImplementation(method, imp_implementationWithBlock(displayOverride(calling: original, display, counts)))
        }
        let flush = #selector(CATransaction.flush)
        if let method = class_getClassMethod(CATransaction.self, flush) {
            let original = unsafeBitCast(method_getImplementation(method), to: Flush.self)
            method_setImplementation(method, imp_implementationWithBlock(flushOverride(calling: original, flush, counts)))
        }
        let activities = CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, activities, true, CFIndex.max) { _, _ in
            MainActor.assumeIsolated { counts.transactionEnded() } // main-proof: main run loop observer
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        return observer
    }

    /// While late passes name their view: `setNeedsDisplay:`, `setNeedsDisplayInRect:` and `setNeedsLayout:` of
    /// `NSView`, and the display of a view's backing layer (it runs the view's `updateLayer()`; with no such
    /// class the names carry no writer). Returns what ``remove(_:)`` puts back.
    static func hookInvalidation(_ counts: WindowDisplayPasses) -> [Unhook] {
        var unhooks: [Unhook] = []
        for (flag, layout) in [(#selector(setter: NSView.needsDisplay), false), (#selector(setter: NSView.needsLayout), true)] {
            guard let method = class_getInstanceMethod(NSView.self, flag) else { continue }
            let original = method_getImplementation(method)
            unhooks.append((method, original))
            method_setImplementation(method, imp_implementationWithBlock(flagOverride(calling: unsafeBitCast(original, to: Flag.self), flag, layout: layout, counts)))
        }
        let rect = #selector(NSView.setNeedsDisplay(_:))
        if let method = class_getInstanceMethod(NSView.self, rect) {
            let original = method_getImplementation(method)
            unhooks.append((method, original))
            method_setImplementation(method, imp_implementationWithBlock(rectOverride(calling: unsafeBitCast(original, to: Rect.self), rect, counts)))
        }
        let display = #selector(CALayer.display)
        if let backing = NSClassFromString("NSViewBackingLayer") ?? NSClassFromString("_NSViewBackingLayer"),
           let method = class_getInstanceMethod(backing, display) {
            let original = method_getImplementation(method)
            unhooks.append((method, original))
            method_setImplementation(method, imp_implementationWithBlock(layerOverride(calling: unsafeBitCast(original, to: LayerDisplay.self), display, counts)))
        }
        return unhooks
    }

    static func remove(_ hooks: [Unhook]) {
        for hook in hooks { method_setImplementation(hook.method, hook.original) }
    }

    private typealias Display = @convention(c) (NSWindow, Selector) -> Void
    private typealias Flush = @convention(c) (AnyClass, Selector) -> Void
    private typealias Flag = @convention(c) (NSView, Selector, ObjCBool) -> Void
    private typealias Rect = @convention(c) (NSView, Selector, NSRect) -> Void
    private typealias LayerDisplay = @convention(c) (CALayer, Selector) -> Void

    private nonisolated static func displayOverride(calling original: Display, _ selector: Selector,
                                                    _ counts: WindowDisplayPasses) -> @convention(block) (NSWindow) -> Void {
        { window in
            if Thread.isMainThread {
                MainActor.assumeIsolated { counts.willDisplay(window) } // main-proof: checked above
            }
            original(window, selector)
        }
    }

    /// `+[CATransaction flush]`, any thread: a flush on the main thread ends its transaction.
    private nonisolated static func flushOverride(calling original: Flush, _ selector: Selector,
                                                  _ counts: WindowDisplayPasses) -> @convention(block) (AnyClass) -> Void {
        { transaction in
            original(transaction, selector)
            if Thread.isMainThread {
                MainActor.assumeIsolated { counts.transactionEnded() } // main-proof: checked above
            }
        }
    }

    private nonisolated static func flagOverride(calling original: Flag, _ selector: Selector, layout: Bool,
                                                 _ counts: WindowDisplayPasses) -> @convention(block) (NSView, ObjCBool) -> Void {
        { view, flag in
            if flag.boolValue, Thread.isMainThread {
                MainActor.assumeIsolated { counts.invalidates(view, layout: layout) } // main-proof: checked above
            }
            original(view, selector, flag)
        }
    }

    private nonisolated static func rectOverride(calling original: Rect, _ selector: Selector,
                                                 _ counts: WindowDisplayPasses) -> @convention(block) (NSView, NSRect) -> Void {
        { view, rect in
            if Thread.isMainThread {
                MainActor.assumeIsolated { counts.invalidates(view, layout: false) } // main-proof: checked above
            }
            original(view, selector, rect)
        }
    }

    private nonisolated static func layerOverride(calling original: LayerDisplay, _ selector: Selector,
                                                  _ counts: WindowDisplayPasses) -> @convention(block) (CALayer) -> Void {
        { layer in
            guard Thread.isMainThread else { return original(layer, selector) }
            // The view's class is read out here: a layer is no main-actor type and does not cross into the closure.
            let view = (layer.delegate as? NSView).map { String(describing: type(of: $0)) } ?? "a layer"
            MainActor.assumeIsolated { counts.layerWillDisplay(view) } // main-proof: checked above
            original(layer, selector)
            MainActor.assumeIsolated { counts.layerDidDisplay() } // main-proof: checked above
        }
    }
}
#endif
