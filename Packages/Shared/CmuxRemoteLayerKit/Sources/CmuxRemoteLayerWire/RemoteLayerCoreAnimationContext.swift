import Foundation
import QuartzCore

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
        // crash-allow: `responds(to:)` is checked before the call; a missing SPI reads as no context
        let selector = NSSelectorFromString("context")
        guard root.responds(to: selector), let context = root.perform(selector)?.takeUnretainedValue() as? NSObject else { return nil }
        self.context = context
    }

    /// Which context this is (two values for the same window's context are equal).
    public var identity: ObjectIdentifier { ObjectIdentifier(context) }

    /// `-[CAContext contextId]`: what a `CALayerHost` in another process shows. 0 when unknown.
    public var id: UInt32 {
        // crash-allow: checked with `responds(to:)` inside `call`
        call(NSSelectorFromString("contextId"), as: (@convention(c) (NSObject, Selector) -> UInt32).self) { $0(context, $1) } ?? 0
    }

    /// `-[CAContext createFencePort]`: a fence the context's next commit waits on. The window server shows that commit
    /// once every send right to the port is gone or a commit of another context carried it (`setFencePort:`), or after
    /// its own timeout. The caller owns the returned send right. 0 when unavailable.
    public func createFencePort() -> mach_port_t {
        // crash-allow: checked with `responds(to:)` inside `call`
        call(NSSelectorFromString("createFencePort"), as: (@convention(c) (NSObject, Selector) -> mach_port_t).self) {
            $0(context, $1)
        } ?? 0
    }

    /// `-[CAContext setFencePort:]`: the context's next commit carries `port`, so another context's commit held on it
    /// shows together with this one. Call it inside the transaction that makes the change.
    @discardableResult
    public func setFencePort(_ port: mach_port_t) -> Bool {
        // crash-allow: checked with `responds(to:)` inside `call`
        call(NSSelectorFromString("setFencePort:"), as: (@convention(c) (NSObject, Selector, mach_port_t) -> Void).self) {
            $0(context, $1, port)
        } != nil
    }

    /// `-[CAContext invalidateFences]`: stops holding this context's commits on fences it made.
    public func invalidateFences() {
        // crash-allow: checked with `responds(to:)` inside `call`
        _ = call(NSSelectorFromString("invalidateFences"), as: (@convention(c) (NSObject, Selector) -> Void).self) { $0(context, $1) }
    }

    /// Calls `selector`'s implementation as `type` when the context has it; nil when it does not.
    private func call<F, R>(_ selector: Selector, as type: F.Type, _ body: (F, Selector) -> R) -> R? {
        guard context.responds(to: selector), let implementation = context.method(for: selector) else { return nil }
        return body(unsafeBitCast(implementation, to: type), selector)
    }
}
