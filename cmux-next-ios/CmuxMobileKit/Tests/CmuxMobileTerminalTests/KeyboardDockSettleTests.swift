#if os(iOS)
import CmuxMobileSupport
import Testing
import UIKit

/// User report 2026-12-10: in New Message the keyboard covered the message bar. On iOS 26.5, back
/// from the photo picker over New Message, the bar sat 64 pt under the keyboard. The picker's sheet shrinks
/// New Message's sheet behind it with a transform on an ancestor. The keyboard's show notification
/// came while that transform still held, so the dock measured the keyboard against a view whose
/// bottom edge sat at 809 instead of 874 (NewMessageKeyboardUITests' keyboard trace: `dv=62,809`,
/// then `dg=603.67` against a keyboard at 539). Undoing the transform changes no bounds, so no
/// layout pass ran and nothing re-read the keyboard.
@MainActor
@Suite(.serialized) struct KeyboardDockSettleTests {
    @Test func theDockReReadsTheKeyboardOnceItsViewSettlesWithoutALayoutPass() async throws {
        try await settle(after: .milliseconds(0))
    }

    /// The covering sheet goes long after the keyboard's notification: the dock still re-reads.
    @Test func aCoveringSheetThatGoesLateIsStillReRead() async throws {
        try await settle(after: .milliseconds(2500))
    }

    /// Display frames this host draws while the test waits.
    private final class FrameCounter: NSObject {
        private(set) var count = 0
        private var link: CADisplayLink?
        override init() {
            super.init()
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }
        @objc private func tick() { count += 1 }
        func stop() { link?.invalidate(); link = nil }
    }

    private func settle(after gap: Duration) async throws {
        let center = NotificationCenter()
        let tracker = MobileKeyboardFrameTracker(notificationCenter: center)
        let controller = UIViewController()
        // The simulator's own screen: a keyboard wider than it reads as an iPad's.
        let screen = UIScreen.main.bounds
        let window = UIWindow(frame: screen)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        // The sheet's container, and New Message's view in it.
        let container = UIView(frame: screen)
        controller.view.addSubview(container)
        let view = UIView(frame: CGRect(x: 0, y: 62, width: screen.width, height: screen.height - 62))
        container.addSubview(view)
        let dock = MobileKeyboardDock(view: view, usesBottomSafeArea: false, keyboard: tracker)
        let bar = UIView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 44),
            bar.bottomAnchor.constraint(equalTo: dock.guide.topAnchor),
        ])
        view.layoutIfNeeded()

        // A sheet over it shrinks it back from its top edge (iOS 26.5: its bottom 65 pt up).
        container.layer.anchorPoint = CGPoint(x: 0.5, y: 62 / screen.height)
        container.frame = screen
        container.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        let shrunk = view.convert(view.bounds, to: window)
        #expect(shrunk.maxY < screen.maxY - 50, "the view is shrunk back: \(shrunk)")

        // The keyboard shows while the shrink still holds.
        let shown = CGRect(x: 0, y: screen.maxY - 335, width: screen.width, height: 335)
        center.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: shown,
            UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
            UIResponder.keyboardAnimationCurveUserInfoKey: 7,
        ])
        center.post(name: UIResponder.keyboardDidChangeFrameNotification, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: shown,
            UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
            UIResponder.keyboardAnimationCurveUserInfoKey: 7,
        ])
        try await Task.sleep(for: gap)
        // The sheet over it goes: the shrink is undone with no layout pass of the view.
        container.transform = .identity
        #expect(abs(view.convert(view.bounds, to: window).maxY - screen.maxY) < 0.5)

        // A few display frames later the bar sits on the keyboard.
        // At least 0.5 s and 20 display frames (a slow simulator host draws fewer per second),
        // at most 5 s.
        let frames = FrameCounter()
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .seconds(5),
              ContinuousClock.now - start < .milliseconds(500) || frames.count < 20 {
            try await Task.sleep(for: .milliseconds(50))
        }
        frames.stop()
        bar.layer.removeAllAnimations()
        let barBottom = bar.convert(bar.bounds, to: window).maxY
        #expect(abs(barBottom - shown.minY) < 0.5,
                "the bar's bottom \(barBottom) is on the keyboard's top \(shown.minY) (display frames in 0.5 s: \(frames.count); guide \(dock.guide.layoutFrame.minY); view \(view.convert(view.bounds, to: window)))")
        withExtendedLifetime(dock) {}
        window.isHidden = true
    }
}
#endif
