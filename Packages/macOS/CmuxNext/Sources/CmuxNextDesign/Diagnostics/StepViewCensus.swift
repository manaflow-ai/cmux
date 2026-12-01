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
/// pixels drawn). Each step then writes four lines before its end: `census_layout`, `census_resize`, `census_still`
/// (layouts of a view at the bounds size of its own last layout) and `census_display`, each `n=<calls>` and
/// `top=<Class>:<calls>,...` (display adds `:<kilopixels>:<microseconds>`, the time inside the layer's display).
enum StepViewCensus {
    static let enabled = ProcessInfo.processInfo.environment["CMUX_NEXT_STEP_CENSUS"] == "1"

    private struct Tally {
        var layouts: [ObjectIdentifier: Int] = [:]
        var resizes: [ObjectIdentifier: Int] = [:]
        var displays: [ObjectIdentifier: (calls: Int, pixels: Double, nanos: UInt64)] = [:]
        /// Layouts of a view at the size of its own last layout (``lastLaidOut``): the work a size-only step skips.
        var stills: [ObjectIdentifier: Int] = [:]
        /// Each layer display of a megapixel or more: who it is, where, and the time inside it.
        var big: [String] = []
        /// Layouts at an unchanged size of SwiftUI hosting and glass views, by the classes of the two views above them.
        var stillChains: [String: Int] = [:]
        var classes: [ObjectIdentifier: AnyClass] = [:]
    }

    nonisolated(unsafe) private static var tally = Tally()
    nonisolated(unsafe) private static var installed = false
    /// Each view's bounds size at its last layout, across steps (by instance).
    nonisolated(unsafe) private static var lastLaidOut: [ObjectIdentifier: CGSize] = [:]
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
        let layouts = t.layouts.values.reduce(0, +), resizes = t.resizes.values.reduce(0, +), stills = t.stills.values.reduce(0, +)
        let displays = t.displays.values.reduce(0) { $0 + $1.calls }
        let pixels = t.displays.values.reduce(0) { $0 + $1.pixels }
        let shown = t.displays.sorted { $0.value.pixels > $1.value.pixels }.prefix(18)
            .map { "\(name($0.key)):\($0.value.calls):\(Int($0.value.pixels / 1000)):\($0.value.nanos / 1000)" }.joined(separator: ",")
        let displayNanos = t.displays.values.reduce(0) { $0 + $1.nanos }
        let layoutTop = top(t.layouts), resizeTop = top(t.resizes), stillTop = top(t.stills), kpx = Int(pixels / 1000), displayUs = displayNanos / 1000
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_layout ms=0.000 n=\(layouts, privacy: .public) top=\(layoutTop, privacy: .public)")
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_resize ms=0.000 n=\(resizes, privacy: .public) top=\(resizeTop, privacy: .public)")
        let big = t.big.prefix(6).joined(separator: "|")
        let chains = t.stillChains.sorted { $0.value > $1.value }.prefix(14).map { "\($0.key):\($0.value)" }.joined(separator: ",")
        if !chains.isEmpty { logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_still_chain ms=0.000 top=\(chains, privacy: .public)") }
        if !big.isEmpty { logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_bigdraw ms=0.000 n=\(t.big.count, privacy: .public) draws=\(big, privacy: .public)") }
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_still ms=0.000 n=\(stills, privacy: .public) top=\(stillTop, privacy: .public)")
        logger.debug("\(kind, privacy: .public) step=\(step, privacy: .public) census_display ms=0.000 n=\(displays, privacy: .public) kpx=\(kpx, privacy: .public) us=\(displayUs, privacy: .public) top=\(shown, privacy: .public)")
    }

    /// A view's class and the classes of the two views above it, `Class<Super<Super`.
    @MainActor private static func chain(of view: NSView) -> String {
        func bare(_ object: AnyObject) -> String {
            let full = NSStringFromClass(object_getClass(object) ?? NSObject.self)
            return String((full.split(separator: ".").last.map(String.init) ?? full).prefix(40))
        }
        var names = [bare(view)]
        var up = view.superview
        while let next = up, names.count < 3 { names.append(bare(next)); up = next.superview }
        return names.joined(separator: "<")
    }

    /// A big draw's owner: its class, the classes of three views above it, its frame in the window, hidden, alpha.
    nonisolated private static func describe(_ owner: AnyObject, px: Double, nanos: UInt64) -> String {
        func bare(_ object: AnyObject) -> String {
            let full = NSStringFromClass(object_getClass(object) ?? NSObject.self)
            return String((full.split(separator: ".").last.map(String.init) ?? full).prefix(32))
        }
        var text = "\(bare(owner)):\(Int(px / 1000))kpx:\(nanos / 1000)us"
        guard let view = owner as? NSView else { return text }
        MainActor.assumeIsolated { // main-proof: the display hook runs on main only
            var chain: [String] = []
            var up = view.superview
            while let next = up, chain.count < 3 { chain.append(bare(next)); up = next.superview }
            let frame = view.convert(view.bounds, to: nil)
            text += ":in=\(chain.joined(separator: "<")):at=\(Int(frame.minX)),\(Int(frame.minY)),\(Int(frame.width))x\(Int(frame.height))"
            text += ":hidden=\(view.isHiddenOrHasHiddenAncestor ? 1 : 0):alpha=\(String(format: "%.2f", view.alphaValue))"
        }
        return text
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
                if Thread.isMainThread {
                    let id = key(view)
                    tally.layouts[id, default: 0] += 1
                    if let v = view as? NSView {
                        let size = MainActor.assumeIsolated { v.bounds.size } // main-proof: checked above
                        let instance = ObjectIdentifier(v)
                        if lastLaidOut[instance] == size {
                            tally.stills[id, default: 0] += 1
                            let name = NSStringFromClass(object_getClass(v) ?? NSView.self)
                            if name.contains("Hosting") || name.contains("Glass") {
                                tally.stillChains[MainActor.assumeIsolated { chain(of: v) }, default: 0] += 1 // main-proof: checked above
                            }
                        }
                        lastLaidOut[instance] = size
                    }
                }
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
                guard Thread.isMainThread, let layer = object as? CALayer, isBacking || backing.map({ !layer.isKind(of: $0) }) ?? true else {
                    return original(object, selector)
                }
                let owner: AnyObject = (layer.delegate as AnyObject?) ?? layer
                let id = key(owner)
                let px = Double(layer.bounds.width * layer.bounds.height * layer.contentsScale * layer.contentsScale)
                let began = DispatchTime.now().uptimeNanoseconds
                original(object, selector)
                let spent = DispatchTime.now().uptimeNanoseconds &- began
                let old = tally.displays[id] ?? (0, 0, 0)
                tally.displays[id] = (old.calls + 1, old.pixels + px, old.nanos &+ spent)
                if px >= 1_000_000 { tally.big.append(describe(owner, px: px, nanos: spent)) }
            }
            method_setImplementation(method, imp_implementationWithBlock(block))
        }
    }
}
