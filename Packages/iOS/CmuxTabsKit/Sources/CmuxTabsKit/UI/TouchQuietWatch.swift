#if os(iOS)
import QuartzCore
import SwiftUI
import UIKit

/// The app's touches, for `TouchQuiet`: a recognizer on the tabs screen's window that sees every
/// touch and takes none (it never recognizes, cancels or delays anything).
@MainActor
public struct TabsKitTouchQuiet {
    public init() {}
    private(set) static var clock = TouchQuiet()

    /// The person is not touching the screen and has not for `TouchQuiet.settle` seconds. True
    /// before any window is watched.
    public static var isQuiet: Bool { clock.isQuiet(now: CACurrentMediaTime()) }

    /// Seconds until the screen is quiet, if no touch comes (0 when it is; `TouchQuiet.settle`
    /// while a touch is down).
    public static var untilQuiet: Double {
        guard let at = clock.quietAt() else { return TouchQuiet.settle }
        return max(0, at - CACurrentMediaTime())
    }

    static func watch(_ window: UIWindow) {
        guard !(window.gestureRecognizers ?? []).contains(where: { $0 is TouchQuietRecognizer }) else { return }
        window.addGestureRecognizer(TouchQuietRecognizer())
    }

    fileprivate static func began(_ count: Int, at time: Double) { for _ in 0..<count { clock.began(at: time) } }
    fileprivate static func ended(_ count: Int, at time: Double) { for _ in 0..<count { clock.ended(at: time) } }
}

/// Sees the window's touches and never recognizes: every other recognizer and view gets them as
/// before (no cancel, no delay, recognized alongside any).
private final class TouchQuietRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
    /// Touches this recognizer counted down and has not seen end: ended at a reset, so a touch
    /// whose end never came (the recognizer reset under it) never holds the drawings back for good.
    private var down = 0

    init() {
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        down += touches.count
        TabsKitTouchQuiet.began(touches.count, at: touches.first?.timestamp ?? CACurrentMediaTime())
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        lifted(touches.count, at: touches.first?.timestamp ?? CACurrentMediaTime())
        finishIfLifted(event)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        lifted(touches.count, at: CACurrentMediaTime())
        finishIfLifted(event)
    }

    override func reset() {
        super.reset()
        lifted(down, at: CACurrentMediaTime())
    }

    private func lifted(_ count: Int, at time: Double) {
        let count = min(count, down)
        guard count > 0 else { return }
        down -= count
        TabsKitTouchQuiet.ended(count, at: time)
    }

    /// The last touch is up: back to `.possible` for the next (failing resets the recognizer).
    private func finishIfLifted(_ event: UIEvent) {
        let down = event.allTouches?.contains { $0.phase != .ended && $0.phase != .cancelled } ?? false
        if !down { state = .failed }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}

/// Puts `TabsKitTouchQuiet`'s watch on the window this view is in.
struct TouchQuietAnchor: UIViewRepresentable {
    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {}

    final class AnchorView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let window { TabsKitTouchQuiet.watch(window) }
        }
    }
}
#endif
