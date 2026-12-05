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
/// `presentation()` at the time that one read used, which a linear clock on the same layer gives. Both springs must be
/// within 0.5 pt of the shown width at that time.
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
            // The layer's own clock: a linear move of `zPosition` by 1 per ms since the spring began. One `presentation()`
            // evaluates both at the one time Core Animation used, whichever time that is (this read's, or its frame's).
            let clock = CABasicAnimation(keyPath: "zPosition")
            clock.fromValue = 0
            clock.toValue = 10_000
            clock.duration = 10
            clock.beginTime = spring.beginTime
            layer.add(clock, forKey: "clock")
            CATransaction.flush()
            let presented = try #require(layer.presentation(), "SETUP: the layer has no presentation after a commit")
            let (shown, t) = (presented.bounds.size.width, Double(presented.zPosition) / 1_000)
            try #require(t > 0 && t < 1, "SETUP: the layer's clock reads \(t) s since the spring began")
            let left = t >= spring.duration ? 0 : Self.left(mass: spring.mass, stiffness: spring.stiffness, damping: spring.damping,
                                                             velocity: spring.initialVelocity, at: t)
            let (test, product) = (rest + change * CGFloat(left), rest + change * CGFloat(PaneCommitMotion.left(of: spring, at: t)))
            #expect(abs(shown - test) < 0.5, "\(token) \(age) s in: Core Animation shows \(shown) pt at \(t) s; the test's spring reads \(test) pt")
            #expect(abs(shown - product) < 0.5, "\(token) \(age) s in: Core Animation shows \(shown) pt at \(t) s; the product's spring reads \(product) pt")
        }
    }
}
