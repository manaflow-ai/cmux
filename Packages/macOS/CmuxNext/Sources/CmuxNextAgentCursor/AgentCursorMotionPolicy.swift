public import Foundation
public import QuartzCore

/// Motion policy injected by the app (backed by `Motion.cursor` in `CmuxNextDesign`) so
/// `CmuxNextAgentCursor` stays in the domain layer without depending on `CmuxNextDesign`.
@MainActor
public struct AgentCursorMotionPolicy {
    public var animatesMovement: @MainActor () -> Bool
    public var animatesMovementInLayer: @MainActor (CALayer?) -> Bool
    public var cursorSpeed: @MainActor (CALayer) -> Double?
    public var glideSpeed: @MainActor (_ natural: TimeInterval, _ realTime: Bool, _ layer: CALayer) -> Double?
    public var idleFade: (@MainActor (_ delay: CFTimeInterval, _ layer: CALayer) -> CABasicAnimation)?

    public init(
        animatesMovement: @escaping @MainActor () -> Bool = { true },
        animatesMovementInLayer: @escaping @MainActor (CALayer?) -> Bool = { _ in true },
        cursorSpeed: @escaping @MainActor (CALayer) -> Double? = { _ in 1 },
        glideSpeed: @escaping @MainActor (TimeInterval, Bool, CALayer) -> Double? = { natural, _, _ in natural > 0 ? 1 : nil },
        idleFade: (@MainActor (CFTimeInterval, CALayer) -> CABasicAnimation)? = nil
    ) {
        self.animatesMovement = animatesMovement
        self.animatesMovementInLayer = animatesMovementInLayer
        self.cursorSpeed = cursorSpeed
        self.glideSpeed = glideSpeed
        self.idleFade = idleFade
    }
}
