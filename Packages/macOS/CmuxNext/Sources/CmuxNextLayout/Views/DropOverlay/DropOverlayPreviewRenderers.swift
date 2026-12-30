import AppKit
import CmuxNextDesign

/// `splitPreview`: the panes the drop creates, at their final sizes. The
/// incoming pane is glass with the label; the existing pane keeps an
/// outline, so the user sees both halves and the gap between them. A
/// center or column drop shows the incoming pane only.
final class SplitPreviewRenderer: DropOverlayRenderer {
    struct ExistingUpdateKey: Equatable {
        let rect: CGRect?
        let cornerRadius: CGFloat
        let opacity: Float
    }

    struct ExistingShapeKey: Equatable {
        let rect: CGRect
        let cornerRadius: CGFloat
    }

    struct ColorKey: Equatable {
        let stroke: CGColor
        let fill: CGColor
        let dash: CGFloat
        let labelInk: CGColor
    }

    let style = DropOverlayStyle.splitPreview
    let view = DropOverlayRenderers.container()
    let existing = DropOverlayRenderers.shape()
    private let incoming: OverlaySurfaceView
    private let label = DropOverlayLabel()
    private(set) var appliedExistingKey: ExistingUpdateKey?
    private(set) var appliedExistingShapeKey: ExistingShapeKey?
    private(set) var appliedColorKey: ColorKey?

    init(material: OverlayMaterial?) {
        incoming = OverlaySurfaceView(material: material)
        view.layer?.addSublayer(existing)
        view.addSubview(incoming)
        view.addSubview(label.field)
    }

    var material: OverlayMaterial? { incoming.material }
    func pinMaterial(_ material: OverlayMaterial?) { incoming.materialOverride = material }

    func update(_ frame: DropOverlayFrame) {
        let split = DropOverlayGeometry.splitPreview(region: frame.region, zone: frame.zone,
                                                     gap: CGFloat(DropOverlayTunables.splitGap.value))
        // A floating target (no pane chrome, column gap) keeps its own rect.
        let incomingRect = frame.zone.splits ? split.incoming : frame.target
        if incoming.frame != incomingRect { incoming.frame = incomingRect }
        if incoming.cornerRadius != frame.cornerRadius { incoming.cornerRadius = frame.cornerRadius }
        let opacity: Float = split.existing != nil ? Float(DropOverlayTunables.splitExistingOpacity.value) : 0
        let existingKey = ExistingUpdateKey(rect: split.existing, cornerRadius: frame.cornerRadius, opacity: opacity)
        if appliedExistingKey != existingKey || (split.existing != nil && existing.path == nil) {
            Motion.panes.transaction(nil) {
                if let rect = split.existing {
                    let shapeKey = ExistingShapeKey(rect: rect, cornerRadius: frame.cornerRadius)
                    if appliedExistingShapeKey != shapeKey || existing.path == nil {
                        existing.path = DropOverlayGeometry.roundedRect(rect.insetBy(dx: 0.5, dy: 0.5), frame.cornerRadius)
                        appliedExistingShapeKey = shapeKey
                    }
                    if existing.opacity != opacity { existing.opacity = opacity }
                } else if existing.opacity != 0 {
                    existing.opacity = 0
                }
            }
            appliedExistingKey = existingKey
        }
        label.place(in: incomingRect, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let line = Palette.tunable(DropOverlayTunables.color.value)
            let strokeCG = line.cgColor
            let fillCG = line.withAlphaComponent(line.alphaComponent * 0.08).cgColor
            let dash = Metrics.space2
            let labelColor = Palette.textPrimary
            let key = ColorKey(stroke: strokeCG, fill: fillCG, dash: dash, labelInk: labelColor.cgColor)
            if appliedColorKey != key {
                if existing.strokeColor != strokeCG { existing.strokeColor = strokeCG }
                if existing.fillColor != fillCG { existing.fillColor = fillCG }
                if existing.lineWidth != 1 { existing.lineWidth = 1 }
                if appliedColorKey?.dash != dash || existing.lineDashPattern == nil {
                    let dashNumber = NSNumber(value: Double(dash))
                    existing.lineDashPattern = [dashNumber, dashNumber]
                }
                label.applyTheme(labelColor)
                appliedColorKey = key
            }
        }
        incoming.applyTheme()
    }
}

/// `tabGhost`: a glass tab pill where the tab will sit in the destination
/// pane's strip, over a faint tint of the target.
final class TabGhostRenderer: DropOverlayRenderer {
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
        let labelInk: CGColor
        let iconInk: CGColor
    }

    let style = DropOverlayStyle.tabGhost
    let view = DropOverlayRenderers.container()
    let tint = DropOverlayRenderers.shape()
    private let pill: OverlaySurfaceView
    private let icon = NSImageView()
    private let label = ChromeLabel(labelWithString: "")
    private(set) var appliedTintUpdateKey: TintUpdateKey?
    private(set) var appliedTintShapeKey: TintShapeKey?
    private(set) var appliedColorKey: ColorKey?

    init(material: OverlayMaterial?) {
        pill = OverlaySurfaceView(material: material)
        view.layer?.addSublayer(tint)
        icon.image = DropOverlayGlyph.image(.workspaceNew)
        label.font = Typography.bodyEmphasized
        label.lineBreakMode = .byTruncatingTail
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.spacing = Metrics.space3
        stack.translatesAutoresizingMaskIntoConstraints = false
        let content = pill.contentView
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Metrics.tabContentLeadingInset),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: content.trailingAnchor, constant: -Metrics.space4),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])
        view.addSubview(pill)
    }

    var material: OverlayMaterial? { pill.material }
    func pinMaterial(_ material: OverlayMaterial?) { pill.materialOverride = material }

    func update(_ frame: DropOverlayFrame) {
        let opacity = Float(DropOverlayTunables.ghostRegionOpacity.value)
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
        let inset = max(0, (Metrics.tabStripHeight - Metrics.tabHeight) / 2) + Metrics.tabBackgroundInset
        let rect = DropOverlayGeometry.tabPill(target: frame.target, width: CGFloat(DropOverlayTunables.ghostWidth.value),
                                               height: Metrics.tabHeight, inset: max(inset, Metrics.space1))
        if pill.frame != rect { pill.frame = rect }
        let radius = Metrics.itemCornerRadius
        if pill.cornerRadius != radius { pill.cornerRadius = radius }
        let font = Typography.bodyEmphasized
        if label.font != font { label.font = font }
        if label.stringValue != frame.label { label.stringValue = frame.label }
        let hideLabel = !frame.showsLabel || frame.label.isEmpty
        if label.isHidden != hideLabel { label.isHidden = hideLabel }
    }

    func applyTheme() {
        view.performWithTheme {
            let tintCG = Palette.tunable(DropOverlayTunables.color.value).cgColor
            let labelColor = Palette.textPrimary
            let iconColor = Palette.textSecondary
            let key = ColorKey(tint: tintCG, labelInk: labelColor.cgColor, iconInk: iconColor.cgColor)
            if appliedColorKey != key {
                if tint.fillColor != tintCG { tint.fillColor = tintCG }
                if label.textColor != labelColor { label.textColor = labelColor }
                if icon.contentTintColor != iconColor { icon.contentTintColor = iconColor }
                appliedColorKey = key
            }
        }
        pill.applyTheme()
    }
}
