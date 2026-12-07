#if os(iOS)
import Observation
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// The finger on the terminal composer field, for the drawn surface's touch light
/// (`ComposerFieldSurface`), where the interactive glass would light under it. Observable on its
/// own, so a moving finger redraws only the surface, not the composer.
@MainActor
@Observable
final class ComposerFieldPress {
    /// The last touch, in the field's own space.
    private(set) var point: CGPoint = .zero
    /// A finger is on the field.
    private(set) var isDown = false
    /// Counts the touches that landed: each one flares the light again.
    private(set) var touches = 0

    /// A touch at `point` (field space), or nil when it lifted.
    func update(_ point: CGPoint?) {
        guard let point else {
            isDown = false
            return
        }
        self.point = point
        if !isDown {
            isDown = true
            touches += 1
        }
    }
}

/// Watches the composer field's touches for its touch light and takes none of them: it never
/// recognizes, delays or cancels a touch, and runs beside every other gesture, so typing, the
/// caret, selection, scrolling and the edit menu work as they do without it.
final class ComposerPressObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    /// A touch at a point in the view's visible bounds, or nil when it lifted or was cancelled.
    private let onChange: @MainActor (CGPoint?) -> Void

    init(onChange: @escaping @MainActor (CGPoint?) -> Void) {
        self.onChange = onChange
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        report(touches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        report(touches)
    }

    // Lifting or a cancel ends the watch; reset() then reports the lift.
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        if state == .possible { state = .failed }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        if state == .possible { state = .failed }
    }

    override func reset() {
        super.reset()
        onChange(nil)
    }

    /// The point in the view's visible bounds, so a scrolled text view still gives the spot on screen.
    private func report(_ touches: Set<UITouch>) {
        guard let view, let touch = touches.first else { return }
        let point = touch.location(in: view)
        onChange(CGPoint(x: point.x - view.bounds.minX, y: point.y - view.bounds.minY))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}
#endif
