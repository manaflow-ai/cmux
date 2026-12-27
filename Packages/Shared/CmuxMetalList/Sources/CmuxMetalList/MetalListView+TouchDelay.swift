// The moment a held row shows its press, as a UICollectionView cell under the finger: when the scroll view's touch
// delay passes.
#if os(iOS)
import UIKit

/// A view over the list's content, at the back of the scroll view, that reports its touches' begins. The scroll view
/// holds those for its touch delay (`delaysContentTouches`, about 150 ms) as it holds a UICollectionView cell's, and
/// the UIKit list's row shows its press then; a touch that turns into a scroll before the delay never begins here. A
/// tap that ends inside the delay has its begin handed over as it ends: no begin is reported for it.
final class ListTouchDelayView: UIView {
    var onBegan: ((CGPoint) -> Void)?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        accessibilityElementsHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        super.touchesBegan(touches, with: event)
        guard let touch = touches.first, touch.phase != .ended, touch.phase != .cancelled else { return }
        onBegan?(touch.location(in: self))
    }
}

extension MetalListView {
    func installTouchDelay() {
        touchDelayView.onBegan = { [weak self] point in
            guard let self else { return }
            self.touchDelayPassed(at: self.convert(point, from: self.touchDelayView))
        }
        scrollView.insertSubview(touchDelayView, at: 0)
    }

    /// A finger held at `point` (this view's coordinates) past the scroll view's touch delay: the row under it, if
    /// any, goes to the host (`onTouchDelay`), which shows its press. The menu's interaction asks for the row's menu
    /// after that (6 to 176 ms after the delay in the parity runs at cb11ff54 and 87b4d8a9), and the press waited for
    /// the ask: it showed 178 to 358 ms after the touch where the UIKit row's showed at 160 to 182 ms.
    public func touchDelayPassed(at point: CGPoint) {
        guard !engine.isDragging, let row = engine.row(at: point) else { return }
        onTouchDelay?(row.id)
    }

    /// The touch view covers the content (`syncScrollView`).
    func sizeTouchDelayView() {
        let frame = CGRect(origin: .zero, size: scrollView.contentSize)
        if touchDelayView.frame != frame { touchDelayView.frame = frame }
    }
}
#endif
