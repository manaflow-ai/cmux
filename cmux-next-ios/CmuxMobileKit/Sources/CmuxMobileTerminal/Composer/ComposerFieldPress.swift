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

    /// The finger the light follows: the first one down. A second finger neither moves the light
    /// nor ends it.
    private weak var tracked: UITouch?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        if tracked == nil { tracked = touches.first }
        report(touches)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesMoved(touches, with: event)
        report(touches)
    }

    // The tracked finger lifting or cancelled ends the watch and the light (reset() reports the
    // lift again once every finger is up).
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        end(touches)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        end(touches)
    }

    override func reset() {
        super.reset()
        tracked = nil
        onChange(nil)
    }

    private func end(_ touches: Set<UITouch>) {
        guard state == .possible, tracked.map({ touches.contains($0) }) ?? true else { return }
        state = .failed
        onChange(nil)
    }

    /// The tracked finger's point in the view's visible bounds, so a scrolled text view still
    /// gives the spot on screen.
    private func report(_ touches: Set<UITouch>) {
        guard let view, let touch = tracked, touches.contains(touch) else { return }
        let point = touch.location(in: view)
        onChange(CGPoint(x: point.x - view.bounds.minX, y: point.y - view.bounds.minY))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }
}
#endif
