#if canImport(UIKit)
import CmuxConversationGeometry
import UIKit

/// A photo or video tile's loading state: over the tile's fill, at the
/// tile's final size, a soft lighter band sweeps across until the picture
/// (or its poster) is there. The band is still under Reduce Motion and
/// while the tile is off screen (``ConversationMediaShimmer``).
final class ConversationMediaShimmerView: UIView {
    private let band = CAGradientLayer()
    private var placedSize = CGSize.zero
    private(set) var state: ConversationMediaShimmer.State = .hidden

    /// The tile waits for its picture.
    var isLoading = false {
        didSet { if isLoading != oldValue { update() } }
    }

    /// The tile's row is in view (a row scrolled away or waiting for reuse is not).
    var isOnScreen = true {
        didSet { if isOnScreen != oldValue { update() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        clipsToBounds = true
        isHidden = true
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.locations = [0, 0.5, 1]
        // The band leans, its top ahead: x' = x - tan(tilt) * y about its center.
        band.setAffineTransform(CGAffineTransform(a: 1, b: 0, c: -tan(ConversationMediaShimmer.tilt), d: 1, tx: 0, ty: 0))
        layer.addSublayer(band)
        applyColors()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(environmentChanged), name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        // Leaving the foreground drops every layer animation: the sweep starts again on return.
        center.addObserver(self, selector: #selector(environmentChanged), name: UIApplication.didBecomeActiveNotification, object: nil)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (view: ConversationMediaShimmerView, _: UITraitCollection) in
            view.applyColors()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != placedSize else { return }
        placedSize = bounds.size
        update()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        update()
    }

    @objc private func environmentChanged() {
        update()
    }

    private func applyColors() {
        let dark = traitCollection.userInterfaceStyle == .dark
        let clear = UIColor.white.withAlphaComponent(0).cgColor
        band.colors = [clear, UIColor.white.withAlphaComponent(ConversationMediaShimmer.highlightOpacity(dark: dark)).cgColor, clear]
    }

    /// Places the band for the tile's size and starts or stops its sweep.
    private func update() {
        let tile = bounds.size
        state = ConversationMediaShimmer.state(loading: isLoading, onScreen: isOnScreen && window != nil, reduceMotion: UIView.reducesMotion)
        isHidden = state == .hidden
        band.removeAnimation(forKey: "sweep")
        guard state != .hidden, tile.width > 0, tile.height > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        band.bounds = CGRect(origin: .zero, size: ConversationMediaShimmer.bandSize(tile: tile))
        band.position = CGPoint(x: ConversationMediaShimmer.stillCenter(tile: tile), y: tile.height / 2)
        CATransaction.commit()
        guard state == .sweeping else { return }
        let travel = ConversationMediaShimmer.travel(tile: tile)
        let sweep = CAKeyframeAnimation(keyPath: "position.x")
        sweep.values = [travel.lowerBound, travel.upperBound, travel.upperBound]
        sweep.keyTimes = [0, NSNumber(value: ConversationMediaShimmer.sweepDuration / ConversationMediaShimmer.period), 1]
        sweep.duration = ConversationMediaShimmer.period
        sweep.repeatCount = .infinity
        band.add(sweep, forKey: "sweep")
    }
}
#endif
