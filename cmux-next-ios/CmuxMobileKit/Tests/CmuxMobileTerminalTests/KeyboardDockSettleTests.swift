#if os(iOS)
import CmuxMobileSupport
import Testing
import UIKit

/// iOS 26.5: back from the photo picker over New Message, the message bar sat 64 pt under the
/// keyboard (Aziz: "in New MEssage the kaybord overtakes the composer"). The picker's sheet shrinks
/// New Message's sheet behind it with a transform on an ancestor. The keyboard's show notification
/// came while that transform still held, so the dock measured the keyboard against a view whose
/// bottom edge sat at 809 instead of 874 (NewMessageKeyboardUITests' keyboard trace: `dv=62,809`,
/// then `dg=603.67` against a keyboard at 539). Undoing the transform changes no bounds, so no
/// layout pass ran and nothing re-read the keyboard.
@MainActor
@Suite(.serialized) struct KeyboardDockSettleTests {
    @Test func theDockReReadsTheKeyboardOnceItsViewSettlesWithoutALayoutPass() async throws {
        let center = NotificationCenter()
        let tracker = MobileKeyboardFrameTracker(notificationCenter: center)
        let controller = UIViewController()
        let screen = CGRect(x: 0, y: 0, width: 402, height: 874)
        let window = UIWindow(frame: screen)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        // The sheet's container, and New Message's view in it.
        let container = UIView(frame: screen)
        controller.view.addSubview(container)
        let view = UIView(frame: CGRect(x: 0, y: 62, width: 402, height: 812))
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

        // A sheet over it shrinks it back from its top edge (iOS 26.5: its bottom at 809).
        container.layer.anchorPoint = CGPoint(x: 0.5, y: 62 / 874)
        container.frame = screen
        container.transform = CGAffineTransform(scaleX: 0.92, y: 0.92)
        let shrunk = view.convert(view.bounds, to: window)
        #expect(shrunk.maxY < 874 - 50, "the view is shrunk back: \(shrunk)")

        // The keyboard shows while the shrink still holds.
        let shown = CGRect(x: 0, y: 539, width: 402, height: 335)
        center.post(name: UIResponder.keyboardWillChangeFrameNotification, object: nil, userInfo: [
            UIResponder.keyboardFrameEndUserInfoKey: shown,
            UIResponder.keyboardAnimationDurationUserInfoKey: 0.0,
            UIResponder.keyboardAnimationCurveUserInfoKey: 7,
        ])
        // The sheet over it goes: the shrink is undone with no layout pass of the view.
        container.transform = .identity
        #expect(view.convert(view.bounds, to: window).maxY == 874)

        // A few display frames later the bar sits on the keyboard.
        try await Task.sleep(for: .milliseconds(300))
        bar.layer.removeAllAnimations()
        let barBottom = bar.convert(bar.bounds, to: window).maxY
        #expect(abs(barBottom - shown.minY) < 0.5, "the bar's bottom \(barBottom) is on the keyboard's top \(shown.minY)")
        withExtendedLifetime(dock) {}
        window.isHidden = true
    }
}
#endif
