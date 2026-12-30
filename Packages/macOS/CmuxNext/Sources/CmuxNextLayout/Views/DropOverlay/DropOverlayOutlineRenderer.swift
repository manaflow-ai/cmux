import AppKit
import CmuxNextDesign

/// `outline` (the default): the shared `DropOutlineRing` exactly around
/// the rect the drop creates (the split half, the pane, the column gap, the
/// dock band, a strip's insert slot), as classic cmux draws it: the accent
/// at 0.25 inside a 2 pt accent border, radius 8, moved by the compositor. A refused target draws the ring in the danger color with
/// the reason in a small chip.
final class OutlineRenderer: DropOverlayRenderer {
    struct CompanionsKey: Equatable {
        let rects: [CGRect]
        let cornerRadius: CGFloat
    }

    struct ChipKey: Equatable {
        let rect: CGRect
        let refused: Bool
        let label: String
        let minWidth: CGFloat
        let space2: CGFloat
        let space3: CGFloat
        let space6: CGFloat
        let font: NSFont
        let scale: CGFloat
    }

    struct ColorKey: Equatable {
        let companionBorder: CGColor
        let companionCount: Int
        let chipBackground: CGColor
        let labelInk: CGColor
    }

    let style = DropOverlayStyle.outline
    let view = DropOverlayRenderers.container()
    private let ring = DropOutlineRing()
    private let chip = PassthroughView()
    private let label = DropOverlayLabel()
    /// Outlines of the panes the drop resizes, at their final frames (the
    /// final-layout preview): a 1 pt line of the ring color at half strength,
    /// no fill, so the new pane (filled) reads as the change.
    private var companions: [CALayer] = []
    private(set) var appliedCompanionsKey: CompanionsKey?
    private(set) var appliedChipKey: ChipKey?
    private(set) var appliedColorKey: ColorKey?

    var drivesOwnMotion: Bool { true }
    /// The ring's model state (debug and tests).
    var ringFrame: CGRect { ring.layer.frame }
    var ringWidth: CGFloat { ring.layer.borderWidth }
    var ringOpacity: Float { ring.layer.opacity }
    var showsChip: Bool { !chip.isHidden }

    init() {
        view.layer?.addSublayer(ring.layer)
        chip.wantsLayer = true
        chip.layer?.cornerRadius = Metrics.insetCornerRadius
        chip.isHidden = true
        chip.addSubview(label.field)
        view.addSubview(chip)
    }

    func update(_ frame: DropOverlayFrame) {
        // A refused target and a tab strip's insert slot draw the border only.
        let fill = frame.fills && !frame.refused ? DropOutlineTunables.fillOpacity.value : 0
        let colorsChanged = ring.isRefused != frame.refused || ring.fillOpacity != fill || ring.rect == nil
        ring.show(frame.finalTarget, cornerRadius: frame.cornerRadius, refused: frame.refused, animated: frame.animated,
                  spring: DropOverlayTunables.spring.value, appearInset: CGFloat(DropOverlayTunables.appearInset.value),
                  fillOpacity: fill)
        // The ring resolved its colors outside the theme scope; resolve them again inside it.
        if colorsChanged { applyTheme() }
        placeCompanions(frame.refused ? [] : frame.companions, cornerRadius: frame.cornerRadius)
        placeChip(in: frame.finalTarget, frame: frame)
    }

    func hide(animated: Bool) {
        if !chip.isHidden { chip.isHidden = true }
        appliedChipKey = nil
        placeCompanions([], cornerRadius: 0)
        ring.hide(animated: animated)
    }

    func applyTheme() {
        view.performWithTheme {
            ring.applyTheme()
            let line = Palette.tunable(DropOutlineTunables.color.value)
            let companionBorder = line.withAlphaComponent(line.alphaComponent * 0.6).cgColor
            let chipBackground = Palette.elevatedBackground.cgColor
            let labelColor = ring.isRefused ? Palette.danger : Palette.textPrimary
            let key = ColorKey(companionBorder: companionBorder, companionCount: companions.count,
                               chipBackground: chipBackground, labelInk: labelColor.cgColor)
            guard appliedColorKey != key else { return }
            for layer in companions where layer.borderColor != companionBorder {
                layer.borderColor = companionBorder
            }
            if chip.layer?.backgroundColor != chipBackground {
                chip.layer?.backgroundColor = chipBackground
            }
            label.applyTheme(labelColor)
            appliedColorKey = key
        }
    }

    /// Shows one outline per rect (snapped: they mark the result, they do not move between targets).
    private func placeCompanions(_ rects: [CGRect], cornerRadius: CGFloat) {
        let key = CompanionsKey(rects: rects, cornerRadius: cornerRadius)
        guard appliedCompanionsKey != key else { return }
        let grew = rects.count > companions.count
        while companions.count < rects.count {
            let layer = CALayer()
            layer.actions = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "opacity": NSNull(),
                             "borderColor": NSNull(), "borderWidth": NSNull(), "hidden": NSNull()]
            layer.borderWidth = 1
            view.layer?.insertSublayer(layer, below: ring.layer)
            companions.append(layer)
        }
        if grew { applyTheme() }
        Motion.withoutAnimation {
            for (index, layer) in companions.enumerated() {
                guard index < rects.count else {
                    if !layer.isHidden { layer.isHidden = true }
                    continue
                }
                let rect = rects[index]
                let radius = max(0, min(cornerRadius, min(rect.width, rect.height) / 2))
                if layer.isHidden { layer.isHidden = false }
                if layer.frame != rect { layer.frame = rect }
                if layer.cornerRadius != radius { layer.cornerRadius = radius }
            }
        }
        appliedCompanionsKey = key
    }

    /// The reason chip of a refused target, centered in it. Other targets
    /// show no label: the border alone says where the tab lands.
    private func placeChip(in rect: CGRect, frame: DropOverlayFrame) {
        let text = frame.refused ? frame.label : ""
        let space2 = Metrics.space2
        let space3 = Metrics.space3
        let space6 = Metrics.space6
        let key = ChipKey(rect: rect, refused: frame.refused, label: text,
                          minWidth: CGFloat(DropOverlayTunables.labelMinWidth.value),
                          space2: space2, space3: space3, space6: space6, font: Typography.bodyEmphasized,
                          scale: view.window?.backingScaleFactor ?? 2)
        guard appliedChipKey != key else { return }
        let inner = rect.insetBy(dx: space3, dy: space3)
        let labelFrame = DropOverlayFrame(target: inner, region: inner, zone: frame.zone, bounds: frame.bounds,
                                          cornerRadius: 0, label: text, showsLabel: !text.isEmpty)
        label.place(in: CGRect(origin: .zero, size: inner.size), frame: labelFrame)
        let hidden = label.field.isHidden
        if chip.isHidden != hidden { chip.isHidden = hidden }
        appliedChipKey = key
        guard !hidden else { return }
        let field = label.field.frame
        let nextChipFrame = CGRect(x: inner.minX + field.minX - space2, y: inner.minY + field.minY - space2 / 2,
                                   width: field.width + space2 * 2, height: field.height + space2).integral
        if chip.frame != nextChipFrame { chip.frame = nextChipFrame }
        let nextOrigin = CGPoint(x: space2, y: space2 / 2)
        if label.field.frame.origin != nextOrigin { label.field.frame.origin = nextOrigin }
    }
}
