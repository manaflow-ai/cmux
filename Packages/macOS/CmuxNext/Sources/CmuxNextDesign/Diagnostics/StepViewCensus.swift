import AppKit
import Foundation
import ObjectiveC
import os

/// MEASUREMENT BRANCH ONLY (feat-cmux-next-step-cost-bench, never merged): which views each resize step lays out,
/// resizes and redraws, by class, on the live-resize log (``ResizeStepLog``).
///
/// On with `CMUX_NEXT_STEP_CENSUS=1` only (an arm of its own: the counting hooks cost a few microseconds per call). At the
/// first step it replaces, process-wide, `-[NSView layout]` (every view whose `layout()` reaches NSView's, so every
/// override that calls super), `-[NSView setFrameSize:]` (counted only when the size changes) and
/// `-[NSViewBackingLayer display]` / `-[CALayer display]` (a layer drawn again: its view's or its own class, with the
/// pixels drawn). Each step then writes three lines before its end: `census_layout`, `census_resize` and
/// `census_display`, each `n=<calls>` and `top=<Class>:<calls>,...` (display adds `:<kilopixels>`).
enum StepViewCensus {
    static let enabled = ProcessInfo.processInfo.environment["CMUX_NEXT_STEP_CENSUS"] == "1"

    private struct Tally {
        var layouts: [ObjectIdentifier: Int] = [:]
        var resizes: [ObjectIdentifier: Int] = [:]
        var displays: [ObjectIdentifier: (calls: Int, pixels: Double)] = [:]
        var classes: [ObjectIdentifier: AnyClass] = [:]
    }

    nonisolated(unsafe) private static var tally = Tally()
    nonisolated(unsafe) private static var installed = false
    private static let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "live-resize")

    @MainActor static func stepBegan() {
        guard enabled else { return }
        install()
        tally = Tally()
    }

    @MainActor static func stepEnded(kind: String, step: UInt64) {
        guard enabled, installed else { return }
        let t = tally
        tally = Tally()
        func name(_ id: ObjectIdentifier) -> String {
            guard let cls = t.classes[id] else { return "?" }
            let full = NSStringFromClass(cls)
            // Swift module prefixes and generic arguments say nothing more here.
            let bare = full.split(separator: ".").last.map(String.init) ?? full
            return String(bare.prefix(40))
        }
        func top(_ counts: [ObjectIdentifier: Int]) -> String {
            counts.sorted { $0.value > $1.value }.prefix(18).map { "\(name($0.key)):\($0.value)" }.joined(separator: ",")
        }
        let layouts = t.layouts.values.reduce(0, +), resizes = t.resizes.values.reduce(0, +)
        let displays = t.displays.values.reduce(0) { $0 + $1.calls }
        let pixels = t.displays.values.reduce(0) { $0 + $1.pixels }
        let shown = t.displays.sorted { $0.value.pixels > $1.value.pixels }.prefix(18)
            .map { "\(name($0.key)):\($0.value.calls):\(Int($0.value.pixels / 1000))" }.joined(separator: ",")
        let layoutTop = top(t.layouts), resizeTop = top(t.resizes), kpx = Int(pixels / 1000)
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_layout ms=0.000 n=\(layouts, privacy: .public) top=\(layoutTop, privacy: .public)")
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_resize ms=0.000 n=\(resizes, privacy: .public) top=\(resizeTop, privacy: .public)")
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_display ms=0.000 n=\(displays, privacy: .public) kpx=\(kpx, privacy: .public) top=\(shown, privacy: .public)")
    }

    nonisolated private static func key(_ object: AnyObject) -> ObjectIdentifier {
        let cls: AnyClass = object_getClass(object) ?? NSObject.self
        let id = ObjectIdentifier(cls)
        if tally.classes[id] == nil { tally.classes[id] = cls }
        return id
    }

    @MainActor private static func install() {
        guard !installed else { return }
        installed = true
        typealias Plain = @convention(c) (AnyObject, Selector) -> Void
        typealias Sized = @convention(c) (AnyObject, Selector, NSSize) -> Void

        if let method = class_getInstanceMethod(NSView.self, #selector(NSView.layout)) {
            let original = unsafeBitCast(method_getImplementation(method), to: Plain.self)
            let selector = #selector(NSView.layout)
            let block: @convention(block) @Sendable (AnyObject) -> Void = { view in
                if Thread.isMainThread { tally.layouts[key(view), default: 0] += 1 }
                original(view, selector)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        if let method = class_getInstanceMethod(NSView.self, #selector(NSView.setFrameSize(_:))) {
            let original = unsafeBitCast(method_getImplementation(method), to: Sized.self)
            let selector = #selector(NSView.setFrameSize(_:))
            let block: @convention(block) @Sendable (AnyObject, NSSize) -> Void = { view, size in
                if Thread.isMainThread, let v = view as? NSView, MainActor.assumeIsolated({ v.frame.size != size }) { // main-proof: checked above
                    tally.resizes[key(view), default: 0] += 1
                }
                original(view, selector, size)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
        let backing: AnyClass? = NSClassFromString("NSViewBackingLayer")
        for cls in [backing, CALayer.self as AnyClass?].compactMap({ $0 }) {
            guard let method = class_getInstanceMethod(cls, #selector(CALayer.display)) else { continue }
            // Only a class's own method (NSViewBackingLayer's when it has one): an inherited one is CALayer's.
            if cls !== CALayer.self, method_getImplementation(method) == class_getMethodImplementation(CALayer.self, #selector(CALayer.display)) { continue }
            let original = unsafeBitCast(method_getImplementation(method), to: Plain.self)
            let selector = #selector(CALayer.display)
            let isBacking = cls !== CALayer.self
            let block: @convention(block) @Sendable (AnyObject) -> Void = { object in
                if Thread.isMainThread, let layer = object as? CALayer, isBacking || backing.map({ !layer.isKind(of: $0) }) ?? true {
                    let owner: AnyObject = (layer.delegate as AnyObject?) ?? layer
                    let id = key(owner)
                    let px = Double(layer.bounds.width * layer.bounds.height * layer.contentsScale * layer.contentsScale)
                    let old = tally.displays[id] ?? (0, 0)
                    tally.displays[id] = (old.calls + 1, old.pixels + px)
                }
                original(object, selector)
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }
}
