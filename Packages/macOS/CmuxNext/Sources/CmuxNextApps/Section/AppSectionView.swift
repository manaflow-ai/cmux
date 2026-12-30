import AppKit
import CmuxNextDesign

/// An app's sidebar section in AppKit: its scene (``AppSceneHostingView``, AppKit for the kit's list
/// pieces) in the frame of the `apps.section.look` prototype. `native` and `minimal` draw the scene
/// alone, so its rows line up with the built-in rows; `card` puts it on a subtle inset card (the hover
/// fill, the surface corner) with the card's vertical padding. The sidebar's section header row draws
/// the title and owns collapse, so no look draws a header here.
final class AppSectionView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct AppliedLayerKey: Equatable {
        let fill: ColorKey
        let scale: CGFloat
    }

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let inset: CGFloat
        let cornerRadius: CGFloat
    }

    let scene: AppSceneHostingView
    private let look: AppSectionLook
    private static let cardActions: [String: any CAAction] = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull()]
    private let card = CALayer()
    private var lastLayoutKey: LayoutKey?
    private var appliedLayerKey: AppliedLayerKey?
    var onLayoutFrames: (@MainActor () -> Void)?
    var onUpdateLayer: (@MainActor () -> Void)?

    init(scene: AppSceneHostingView, look: AppSectionLook) {
        self.scene = scene
        self.look = look
        super.init(frame: .zero)
        wantsLayer = true
        card.cornerCurve = .continuous
        card.actions = Self.cardActions
        card.isHidden = look != .card
        layer?.addSublayer(card)
        addSubview(scene)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }

    /// The card's horizontal inset and its vertical padding (0 for the looks without a card).
    private var cardInset: CGFloat { look == .card ? Metrics.space2 : 0 }

    func preferredHeight(width: CGFloat) -> CGFloat {
        let content = scene.preferredHeight(width: max(0, width - 2 * cardInset))
        return content > 0 ? content + 2 * cardInset : 0
    }

    override func layout() {
        super.layout()
        let inset = cardInset
        let radius = Metrics.surfaceCornerRadius
        let key = LayoutKey(bounds: bounds, inset: inset, cornerRadius: radius)
        guard lastLayoutKey != key else { return }
        lastLayoutKey = key
        let box = bounds.insetBy(dx: inset, dy: 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if card.frame != box { card.frame = box }
        if card.cornerRadius != radius { card.cornerRadius = radius }
        CATransaction.commit()
        let sceneFrame = CGRect(x: box.minX, y: inset, width: box.width, height: max(0, box.height - 2 * inset))
        if scene.frame != sceneFrame { scene.frame = sceneFrame }
        onLayoutFrames?()
    }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let fill = Palette.hoverFill
            let key = ColorKey(fill).map { AppliedLayerKey(fill: $0, scale: scale) }
            if let key, appliedLayerKey == key { return }
            card.backgroundColor = fill.cgColor
            appliedLayerKey = key
            onUpdateLayer?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        needsDisplay = true
    }
}
