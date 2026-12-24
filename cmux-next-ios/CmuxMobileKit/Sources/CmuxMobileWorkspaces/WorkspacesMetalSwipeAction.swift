#if os(iOS)
import UIKit

/// One trailing swipe action over the Metal list, drawn as the UICollectionView list's are on iOS 26 and later: a
/// capsule in the action's colour with its symbol, the title under it in secondary text, the pair centred on the row.
/// Measured from the UIKit list's swipe in the parity UI run's video (69ac7ef7, 3 px a point): capsules 60 x 33 pt,
/// 10 pt apart and 10 pt from the trailing edge, the title's baseline 13.3 pt under the capsule (4 pt between them),
/// the xmark glyph 13.7 pt (a 17 pt symbol). Each action springs in from nothing once the row has slid past its slot's
/// trailing edge, and out again below it, on the UIKit list's spring: a fit of its Close and Mark as Read capsules'
/// widths, frame by frame (rms 1.4%), gives response 0.48 to 0.51 s and damping 0.72 to 0.73 (peak 1.044 at 0.32 s,
/// within 1% by 0.5 s). 1.1 s, used before, was the settle time, not the response.
@MainActor
final class WorkspacesMetalSwipeAction: UIControl {
    static let capsule = CGSize(width: 60, height: 33)
    static let spacing: CGFloat = 10
    static let titleGap: CGFloat = 4
    /// The width each action takes, its gap included; the row opens by `margin` plus this per action.
    static var pitch: CGFloat { capsule.width + spacing }
    static var margin: CGFloat { spacing }
    static let symbol = UIImage.SymbolConfiguration(pointSize: 17, weight: .regular)
    /// The reveal's spring: its response (`springDuration`) and its bounce (1 minus the damping ratio).
    static let springResponse: TimeInterval = 0.5
    static let springBounce: CGFloat = 0.27

    let action: UIContextualAction
    let pill = UIView()
    let icon = UIImageView()
    let title = UILabel()
    /// Whether it is shown (springing in or in), against the room the row leaves.
    private(set) var revealed = false

    init(_ action: UIContextualAction, font: UIFont) {
        self.action = action
        super.init(frame: .zero)
        pill.backgroundColor = action.backgroundColor
        pill.layer.cornerCurve = .continuous
        pill.layer.cornerRadius = Self.capsule.height / 2
        pill.isUserInteractionEnabled = false
        icon.image = action.image?.applyingSymbolConfiguration(Self.symbol) ?? action.image
        icon.tintColor = .white
        icon.contentMode = .center
        title.text = action.title
        title.font = font
        title.textColor = .secondaryLabel
        title.textAlignment = .center
        title.isUserInteractionEnabled = false
        pill.addSubview(icon)
        addSubview(pill)
        addSubview(title)
        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = action.title
        accessibilityIdentifier = "workspaces.swipe.\(action.title ?? "")"
        // Hidden by its scale alone: the UIKit list's capsule is opaque at a quarter of its size.
        transform = CGAffineTransform(scaleX: 0.001, y: 0.001)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Its height: the capsule, the gap and the title's line.
    var groupHeight: CGFloat { Self.capsule.height + Self.titleGap + ceil(title.font.lineHeight) }

    override func layoutSubviews() {
        super.layoutSubviews()
        pill.frame = CGRect(x: (bounds.width - Self.capsule.width) / 2, y: 0, width: Self.capsule.width, height: Self.capsule.height)
        icon.frame = pill.bounds
        title.frame = CGRect(x: -Self.spacing / 2, y: Self.capsule.height + Self.titleGap,
                             width: bounds.width + Self.spacing, height: ceil(title.font.lineHeight))
    }

    /// Springs it in or out as the room the row leaves passes its slot's trailing edge (`threshold`).
    func reveal(_ shown: Bool, animated: Bool) {
        guard shown != revealed else { return }
        revealed = shown
        let apply = { self.transform = shown ? .identity : CGAffineTransform(scaleX: 0.001, y: 0.001) }
        guard animated, !UIAccessibility.isReduceMotionEnabled else { return apply() }
        UIView.animate(springDuration: Self.springResponse, bounce: Self.springBounce, initialSpringVelocity: 0, delay: 0,
                       options: [.beginFromCurrentState, .allowUserInteraction], animations: apply)
    }

    /// The room at which the action at `index` (0: the trailing one) shows: its slot's trailing edge.
    static func threshold(_ index: Int) -> CGFloat { margin + pitch * CGFloat(index) }

    /// The room the row leaves for `count` actions when open.
    static func openWidth(_ count: Int) -> CGFloat { margin + pitch * CGFloat(count) }
}
#endif
