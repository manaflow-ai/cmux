import Foundation
import os
import QuartzCore

/// The private QuartzCore methods ``RemoteLayerCoreAnimationContext`` calls, declared once so each selector is spelled
/// in one place and taken with `#selector`. Nothing conforms to it: a call looks its method up on the object
/// (`responds(to:)`, then `method(for:)`), so a macOS without one reads as no context or no fence, never a trap.
@objc protocol RemoteLayerCoreAnimationMethods {
    /// `-[CALayer context]`: the `CAContext` of the tree a root layer is in.
    @objc(context) func context() -> NSObject?
    /// `-[CAContext contextId]`.
    @objc(contextId) func contextId() -> UInt32
    /// `-[CAContext createFencePort]`.
    @objc(createFencePort) func createFencePort() -> mach_port_t
    /// `-[CAContext setFencePort:]`.
    @objc(setFencePort:) func setFencePort(_ port: mach_port_t)
    /// `-[CAContext invalidateFences]`.
    @objc(invalidateFences) func invalidateFences()
}

/// A window's Core Animation context (`CAContext`), reached from any layer of its tree: the context id a pane shows,
/// and the fence calls that resize a pane in step with its helper (``RemoteLayerFenceInbox``). `CAContext` and
/// `-[CALayer context]` are QuartzCore's private API, the same calls browsers use to show and resize content drawn in
/// another process. Every call is looked up first; one that is missing reads as no context or no fence, never a trap.
@MainActor
public struct RemoteLayerCoreAnimationContext {
    private let context: NSObject

    /// The context of the tree `layer` is in. Nil before the layer is in a window's tree.
    public init?(layer: CALayer) {
        var root = layer
        while let parent = root.superlayer { root = parent }
        let selector = #selector(RemoteLayerCoreAnimationMethods.context)
        guard root.responds(to: selector), let context = root.perform(selector)?.takeUnretainedValue() as? NSObject else { return nil }
        self.context = context
    }

    /// Which context this is (two values for the same window's context are equal).
    public var identity: ObjectIdentifier { ObjectIdentifier(context) }

    /// `-[CAContext contextId]`: what a `CALayerHost` in another process shows. 0 when unknown.
    public var id: UInt32 {
        Self.call(context, #selector(RemoteLayerCoreAnimationMethods.contextId),
                  as: (@convention(c) (NSObject, Selector) -> UInt32).self) { $0(context, $1) } ?? 0
    }

    /// `-[CAContext createFencePort]`: a fence the context's next commit waits on. The window server shows that commit
    /// once every send right to the port is gone or a commit of another context carried it (`setFencePort:`), or after
    /// its own timeout. The caller owns the returned send right. 0 when unavailable.
    public func createFencePort() -> mach_port_t {
        Self.call(context, #selector(RemoteLayerCoreAnimationMethods.createFencePort),
                  as: (@convention(c) (NSObject, Selector) -> mach_port_t).self) { $0(context, $1) } ?? 0
    }

    /// `-[CAContext setFencePort:]`: the context's next commit carries `port`, so another context's commit held on it
    /// shows together with this one. Call it inside the transaction that makes the change.
    @discardableResult
    public func setFencePort(_ port: mach_port_t) -> Bool {
        Self.call(context, #selector(RemoteLayerCoreAnimationMethods.setFencePort(_:)),
                  as: (@convention(c) (NSObject, Selector, mach_port_t) -> Void).self) { $0(context, $1, port) } != nil
    }

    /// `-[CAContext invalidateFences]`: stops holding this context's commits on fences it made.
    public func invalidateFences() {
        Self.invalidateFences(of: context)
    }

    /// ``invalidateFences()`` for any thread: a main thread drawing the next frame waits for a commit the fences hold,
    /// so a deadline that lets them go cannot wait for it.
    public func invalidatorForAnyThread() -> @Sendable () -> Void {
        let context = OSAllocatedUnfairLock(uncheckedState: context)
        return { context.withLockUnchecked { Self.invalidateFences(of: $0) } }
    }

    private nonisolated static func invalidateFences(of context: NSObject) {
        _ = call(context, #selector(RemoteLayerCoreAnimationMethods.invalidateFences),
                 as: (@convention(c) (NSObject, Selector) -> Void).self) { $0(context, $1) }
    }

    /// Calls `selector`'s implementation on `object` as `type` when the object has it; nil when it does not.
    private nonisolated static func call<F, R>(_ object: NSObject, _ selector: Selector, as type: F.Type, _ body: (F, Selector) -> R) -> R? {
        guard object.responds(to: selector), let implementation = object.method(for: selector) else { return nil }
        return body(unsafeBitCast(implementation, to: type), selector)
    }
}
