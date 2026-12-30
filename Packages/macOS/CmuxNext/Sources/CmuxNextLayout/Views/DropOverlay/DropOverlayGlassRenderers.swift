import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// `glassFill` (the original overlay) and `morph`: Liquid Glass filling the
/// target with the label centered in it. Morph differs only in where it
/// starts and which spring moves it (`DropHighlightView`).
final class GlassFillRenderer: DropOverlayRenderer {
    let style: DropOverlayStyle
    let view = DropOverlayRenderers.container()
    let surface: OverlaySurfaceView
    private let label = ChromeLabel(labelWithString: "")
    private(set) var appliedLabelColor: CGColor?

    init(style: DropOverlayStyle, material: OverlayMaterial?) {
        self.style = style
        surface = OverlaySurfaceView(material: material)
        let content = surface.contentView
        label.font = Typography.bodyEmphasized
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Metrics.space3),
        ])
        view.addSubview(surface)
    }

    var material: OverlayMaterial? { surface.material }
    func pinMaterial(_ material: OverlayMaterial?) { surface.materialOverride = material }

    func update(_ frame: DropOverlayFrame) {
        if surface.frame != frame.target { surface.frame = frame.target }
        if surface.cornerRadius != frame.cornerRadius { surface.cornerRadius = frame.cornerRadius }
        let font = Typography.bodyEmphasized
        if label.font != font { label.font = font }
        if label.stringValue != frame.label { label.stringValue = frame.label }
        let hidden = !frame.showsLabel || frame.label.isEmpty || frame.finalTarget.width < CGFloat(DropOverlayTunables.labelMinWidth.value)
        if label.isHidden != hidden { label.isHidden = hidden }
    }

    func applyTheme() {
        view.performWithTheme {
            let ink = Palette.textPrimary
            let resolved = ink.cgColor
            if appliedLabelColor != resolved || label.textColor != ink {
                label.textColor = ink
                appliedLabelColor = resolved
            }
        }
        surface.applyTheme()
    }
}

/// `glassOutline`: a band of glass tracing the target's rounded edge (the
/// surface masked to a ring), so the content stays readable inside.
final class GlassOutlineRenderer: DropOverlayRenderer {
    struct RingShapeKey: Equatable {
        let size: CGSize
        let cornerRadius: CGFloat
        let width: CGFloat
    }

    let style = DropOverlayStyle.glassOutline
    let view = DropOverlayRenderers.container()
    private let surface: OverlaySurfaceView
    let ring = DropOverlayRenderers.shape()
    private let label = DropOverlayLabel()
    private(set) var appliedRingShapeKey: RingShapeKey?
    private(set) var appliedLabelColor: CGColor?

    init(material: OverlayMaterial?) {
        surface = OverlaySurfaceView(material: material)
        surface.wantsLayer = true
        ring.fillRule = .evenOdd
        ring.fillColor = NSColor.black.cgColor
        surface.layer?.mask = ring
        view.addSubview(surface)
        view.addSubview(label.field)
    }

    var material: OverlayMaterial? { surface.material }
    func pinMaterial(_ material: OverlayMaterial?) { surface.materialOverride = material }

    func update(_ frame: DropOverlayFrame) {
        if surface.frame != frame.target { surface.frame = frame.target }
        if surface.cornerRadius != frame.cornerRadius { surface.cornerRadius = frame.cornerRadius }
        let outlineWidth = CGFloat(DropOverlayTunables.outlineWidth.value)
        let shapeKey = RingShapeKey(size: frame.target.size, cornerRadius: frame.cornerRadius, width: outlineWidth)
        if appliedRingShapeKey != shapeKey || ring.path == nil {
            let bounds = CGRect(origin: .zero, size: frame.target.size)
            Motion.panes.transaction(nil) {
                if ring.frame != bounds { ring.frame = bounds }
                ring.path = DropOverlayGeometry.ringPath(bounds, cornerRadius: frame.cornerRadius, width: outlineWidth)
            }
            appliedRingShapeKey = shapeKey
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let ink = Palette.textPrimary
            let resolved = ink.cgColor
            if appliedLabelColor != resolved {
                label.applyTheme(ink)
                appliedLabelColor = resolved
            }
        }
        surface.applyTheme()
    }
}

/// `insetCard`: a faint tint over the target with a glass card in its
/// middle carrying the split glyph and the label.
final class InsetCardRenderer: DropOverlayRenderer {
    struct TintUpdateKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
        let opacity: Float
    }

    struct TintShapeKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
    }

    struct ColorKey: Equatable {
        let tint: CGColor
        let ink: CGColor
    }

    let style = DropOverlayStyle.insetCard
    let view = DropOverlayRenderers.container()
    let tint = DropOverlayRenderers.shape()
    private let card: OverlaySurfaceView
    private let icon = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    private var zone: DropOverlayZone?
    private(set) var appliedTintUpdateKey: TintUpdateKey?
    private(set) var appliedTintShapeKey: TintShapeKey?
    private(set) var appliedColorKey: ColorKey?

    init(material: OverlayMaterial?) {
        card = OverlaySurfaceView(material: material)
        view.layer?.addSublayer(tint)
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.spacing = Metrics.space3
        stack.translatesAutoresizingMaskIntoConstraints = false
        label.font = Typography.bodyEmphasized
        label.lineBreakMode = .byTruncatingTail
        let content = card.contentView
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: content.leadingAnchor, constant: Metrics.space4),
        ])
        view.addSubview(card)
    }

    var material: OverlayMaterial? { card.material }
    func pinMaterial(_ material: OverlayMaterial?) { card.materialOverride = material }

    func update(_ frame: DropOverlayFrame) {
        let opacity = Float(DropOverlayTunables.cardRegionOpacity.value)
        let tintKey = TintUpdateKey(target: frame.target, cornerRadius: frame.cornerRadius, opacity: opacity)
        if appliedTintUpdateKey != tintKey || tint.path == nil {
            let shapeKey = TintShapeKey(target: frame.target, cornerRadius: frame.cornerRadius)
            Motion.panes.transaction(nil) {
                if appliedTintShapeKey != shapeKey || tint.path == nil {
                    tint.path = DropOverlayGeometry.roundedRect(frame.target, frame.cornerRadius)
                    appliedTintShapeKey = shapeKey
                }
                if tint.opacity != opacity { tint.opacity = opacity }
            }
            appliedTintUpdateKey = tintKey
        }
        let rect = DropOverlayGeometry.insetCard(target: frame.target, fraction: DropOverlayTunables.cardWidthFraction.value,
                                                 maxWidth: DropOverlayTunables.cardMaxWidth.value, height: DropOverlayTunables.cardHeight.value)
        if card.frame != rect { card.frame = rect }
        let radius = min(Metrics.panelCornerRadius, rect.height / 2)
        if card.cornerRadius != radius { card.cornerRadius = radius }
        if zone != frame.zone {
            zone = frame.zone
            icon.image = DropOverlayGlyph.image(Self.icon(frame.zone))
        }
        let hideIcon = !DropOverlayTunables.cardShowsIcon.value
        if icon.isHidden != hideIcon { icon.isHidden = hideIcon }
        let font = Typography.bodyEmphasized
        if label.font != font { label.font = font }
        if label.stringValue != frame.label { label.stringValue = frame.label }
        let hideLabel = !frame.showsLabel || frame.label.isEmpty || rect.width < CGFloat(DropOverlayTunables.labelMinWidth.value)
        if label.isHidden != hideLabel { label.isHidden = hideLabel }
    }

    func applyTheme() {
        view.performWithTheme {
            let tintCG = Palette.tunable(DropOverlayTunables.color.value).cgColor
            let ink = Palette.textPrimary
            let key = ColorKey(tint: tintCG, ink: ink.cgColor)
            if appliedColorKey != key {
                if tint.fillColor != tintCG { tint.fillColor = tintCG }
                if label.textColor != ink { label.textColor = ink }
                if icon.contentTintColor != ink { icon.contentTintColor = ink }
                appliedColorKey = key
            }
        }
        card.applyTheme()
    }

    static func icon(_ zone: DropOverlayZone) -> IconName {
        switch zone {
        case .left: .paneSplitLeft
        case .right: .paneSplitRight
        case .top: .paneSplitUp
        case .bottom: .paneSplitDown
        case .center: .workspace
        case .column: .column
        }
    }
}
