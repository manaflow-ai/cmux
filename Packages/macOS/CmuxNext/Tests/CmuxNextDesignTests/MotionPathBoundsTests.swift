@testable import CmuxNextDesign
import QuartzCore
import Testing

/// Bounds are a certificate used to skip tab occlusion sampling. An unknown
/// horizontal trajectory must never be mistaken for a stationary layer.
@MainActor @Suite struct MotionPathBoundsTests {
    private static let now: CFTimeInterval = 1000

    private static func layer() -> CALayer {
        let layer = CALayer()
        layer.position = CGPoint(x: 100, y: 10)
        return layer
    }

    @Test func pathBasedKeyframesCannotCertifyHorizontalBounds() throws {
        let layer = Self.layer()
        let trajectory = CGMutablePath()
        trajectory.move(to: CGPoint(x: 100, y: 10))
        trajectory.addLine(to: CGPoint(x: 300, y: 10))
        let move = CAKeyframeAnimation(keyPath: "position")
        move.path = trajectory
        move.duration = 1
        layer.add(move, forKey: "path")
        let path = MotionPath(layer, "position", now: Self.now)
        #expect(path.hasSegments)
        let end = try #require(path.end)
        #expect(path.xBounds(from: end - 0.5, to: end) == nil)
        // Once the unfilled animation is over, only the model remains.
        #expect(path.xBounds(from: end + 1, to: end + 2) == (100...100))
    }

    @Test func unreadableVerticalValuesDoNotInvalidateHorizontalBounds() throws {
        let layer = Self.layer()
        let move = CABasicAnimation(keyPath: "position.y")
        move.fromValue = 10
        move.toValue = 40
        move.duration = 1
        layer.add(move, forKey: "vertical")
        // Inject a decode failure without relying on invalid CA animation values.
        let path = MotionPath(layer, "position", now: Self.now, kindOf: { _ in nil })
        #expect(path.hasSegments)
        let end = try #require(path.end)
        #expect(path.xBounds(from: end - 0.5, to: end) == (100...100))
    }

    @Test func ordinaryAdditiveMovesRetainTheirConservativeBounds() throws {
        let layer = Self.layer()
        let move = CABasicAnimation(keyPath: "position.x")
        move.fromValue = -40
        move.toValue = 0
        move.isAdditive = true
        move.duration = 1
        layer.add(move, forKey: "move")
        let path = MotionPath(layer, "position", now: Self.now)
        let end = try #require(path.end)
        let bounds = try #require(path.xBounds(from: end - 0.5, to: end))
        #expect(bounds == (60...100))
    }
}
