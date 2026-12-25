#if canImport(UIKit)
import UIKit

/// Reduce Motion's tab zoom, as Safari's: no flight, the screen dissolves from the page to the
/// grid and back (a full-screen cross-dissolve of 50 to 100 ms in Safari, iOS 27.2 simulator,
/// 2026-12-14). Before, the zoom was a cut in one frame.
///
/// The window's picture as it is on screen (the render server's, nothing is drawn again) goes over
/// the window and fades out while the screen under it is already the new one. It takes no touch
/// and is not an accessibility element, so the new screen answers from its first frame.
@MainActor
enum ScreenDissolve {
    static let duration = 0.1

    static func run(over anchor: UIView?) {
        guard let window = anchor?.window, let still = window.snapshotView(afterScreenUpdates: false) else { return }
        still.frame = window.bounds
        still.isUserInteractionEnabled = false
        still.accessibilityElementsHidden = true
        window.addSubview(still)
        // motion: allow this is the Reduce Motion path itself: a 0.1 s cross-dissolve in place (nothing moves).
        UIView.animate(withDuration: duration, delay: 0, options: [.curveEaseOut, .allowUserInteraction]) {
            still.alpha = 0
        } completion: { _ in
            still.removeFromSuperview()
        }
    }
}
#endif
