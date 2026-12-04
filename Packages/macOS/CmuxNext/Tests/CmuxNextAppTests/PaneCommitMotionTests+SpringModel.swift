import AppKit
import CmuxNextDesign
import CmuxNextTestSupport
@testable import CmuxNextLayout
import QuartzCore
import Testing

/// `PaneCommitMotionTests`: the tests read where a layer shows from their own closed form of a spring (``drawn(_:at:)``,
/// ``left(mass:stiffness:damping:velocity:at:)``), and the product hides a pane with its own (`PaneCommitMotion.left`).
/// Both share Core Animation's model on paper only. Here Core Animation itself says where the layer is: a pane motion's
/// spring, begun in the past, on a layer in a window, after a real commit (`CATransaction.flush()`), read from
/// `presentation()`.
extension PaneCommitMotionTests {
    /// The pane motion springs and how long before the read each one began.
    nonisolated static let presentedSprings: [MotionSpring] = [.split, .paneClose, .scroll]
    nonisolated static let presentedAges: [Double] = [0.004, 0.012, 0.025, 0.05, 0.09]

    @Test(arguments: presentedSprings)
    func theTestsSpringReadIsWhereCoreAnimationShowsTheLayer(_ token: MotionSpring) throws {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        defer { window.closeAfterTest() }
        let view = try #require(window.contentView, "SETUP: the window has no content view")
        view.wantsLayer = true
        let root = try #require(view.layer, "SETUP: the content view has no layer")
        let rest: CGFloat = 400, change: CGFloat = -400
        for age in Self.presentedAges {
            let layer = CALayer()
            layer.frame = CGRect(x: 0, y: 0, width: rest, height: 100)
            root.addSublayer(layer)
            defer { layer.removeFromSuperlayer() }
            let spring = Motion.panes.springAnimation(token, "bounds.size", from: NSValue(size: CGSize(width: change, height: 0)), to: NSValue(size: .zero))
            spring.isAdditive = true
            spring.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) - age
            layer.add(spring, forKey: "check")
            CATransaction.flush()
            let before = layer.convertTime(CACurrentMediaTime(), from: nil)
            let shown = try #require(layer.presentation(), "SETUP: the layer has no presentation after a commit").bounds.size.width
            let after = layer.convertTime(CACurrentMediaTime(), from: nil)
            // The read is at a time between `before` and `after`; the width grows on the way, so it is between the two.
            func test(_ now: Double) -> CGFloat {
                let t = now - spring.beginTime
                let left = t >= spring.duration ? 0 : Self.left(mass: spring.mass, stiffness: spring.stiffness, damping: spring.damping,
                                                                 velocity: spring.initialVelocity, at: t)
                return rest + change * CGFloat(left)
            }
            func product(_ now: Double) -> CGFloat { rest + change * CGFloat(PaneCommitMotion.left(of: spring, at: now - spring.beginTime)) }
            let (low, high) = (min(test(before), test(after)), max(test(before), test(after)))
            #expect(shown > low - 0.5 && shown < high + 0.5,
                    "\(token) \(age) s in: Core Animation shows \(shown) pt; the test's spring reads \(low) to \(high) pt (\(after - before) s apart)")
            let (lowProduct, highProduct) = (min(product(before), product(after)), max(product(before), product(after)))
            #expect(shown > lowProduct - 0.5 && shown < highProduct + 0.5,
                    "\(token) \(age) s in: Core Animation shows \(shown) pt; the product's spring reads \(lowProduct) to \(highProduct) pt")
        }
    }
}
