import AppKit
import CmuxNextDesign

/// `outline` (the default): the shared `DropOutlineRing` exactly around
/// the rect the drop creates (the split half, the pane, the column gap, the
/// dock band, a strip's insert slot), as classic cmux draws it: the accent
/// at 0.25 inside a 2 pt accent border, radius 8, moved by the compositor. A refused target draws the ring in the danger color with
/// the reason in a small chip.
final class OutlineRenderer: DropOverlayRenderer {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let ringRefused: Bool
        let ringFillOpacity: Double
        let companionCount: Int
        let line: ColorKey
        let chipBg: ColorKey
        let labelInk: ColorKey
    }

    private struct CompanionsKey: Equatable {
        let rects: [CGRect]
        let cornerRadius: CGFloat
    }

    private struct ChipKey: Equatable {
        let rect: CGRect
        let refused: Bool
        let text: String
        let bounds: CGRect
        let zone: DropOverlayZone
        let font: NSFont
        let labelMinWidth: Double
        let space6: CGFloat
        let space3: CGFloat
        let space2: CGFloat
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
    private var companionRadius: CGFloat = 0
    private var appliedThemeKey: ThemeKey?
    private var lastCompanionsKey: CompanionsKey?
    private var lastChipKey: ChipKey?
    var onApplyTheme: (@MainActor () -> Void)?
    var onPlaceCompanions: (@MainActor () -> Void)?
    var onPlaceChip: (@MainActor () -> Void)?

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
        if colorsChanged {
            appliedThemeKey = nil
            applyTheme()
        }
        placeCompanions(frame.refused ? [] : frame.companions, cornerRadius: frame.cornerRadius)
        placeChip(in: frame.finalTarget, frame: frame)
    }

    func hide(animated: Bool) {
        if !chip.isHidden { chip.isHidden = true }
        appliedThemeKey = nil
        lastChipKey = nil
        placeCompanions([], cornerRadius: 0)
        ring.hide(animated: animated)
    }

    func applyTheme() {
        view.performWithTheme {
            let line = Palette.tunable(DropOutlineTunables.color.value)
            let labelInk = ring.isRefused ? Palette.danger : Palette.textPrimary
            let key = ThemeKey(
                ringRefused: ring.isRefused, ringFillOpacity: ring.fillOpacity, companionCount: companions.count,
                line: ColorKey(line), chipBg: ColorKey(Palette.elevatedBackground), labelInk: ColorKey(labelInk)
            )
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            ring.applyTheme()
            let companionBorder = line.withAlphaComponent(line.alphaComponent * 0.6).cgColor
            for layer in companions { layer.borderColor = companionBorder }
            chip.layer?.backgroundColor = Palette.elevatedBackground.cgColor
            label.applyTheme(labelInk)
            onApplyTheme?()
        }
    }

    /// Shows one outline per rect (snapped: they mark the result, they do not move between targets).
    private func placeCompanions(_ rects: [CGRect], cornerRadius: CGFloat) {
        let key = CompanionsKey(rects: rects, cornerRadius: cornerRadius)
        guard lastCompanionsKey != key else { return }
        lastCompanionsKey = key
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
                guard index < rects.count else { layer.isHidden = true; continue }
                let rect = rects[index]
                layer.isHidden = false
                layer.frame = rect
                layer.cornerRadius = max(0, min(cornerRadius, min(rect.width, rect.height) / 2))
            }
        }
        onPlaceCompanions?()
    }

    /// The reason chip of a refused target, centered in it. Other targets
    /// show no label: the border alone says where the tab lands.
    private func placeChip(in rect: CGRect, frame: DropOverlayFrame) {
        let text = frame.refused ? frame.label : ""
        let space3 = Metrics.space3
        let pad = Metrics.space2
        let key = ChipKey(rect: rect, refused: frame.refused, text: text, bounds: frame.bounds,
                          zone: frame.zone, font: Typography.bodyEmphasized,
                          labelMinWidth: DropOverlayTunables.labelMinWidth.value,
                          space6: Metrics.space6, space3: space3, space2: pad)
        guard lastChipKey != key else { return }
        lastChipKey = key
        let inner = rect.insetBy(dx: space3, dy: space3)
        let labelFrame = DropOverlayFrame(target: inner, region: inner, zone: frame.zone, bounds: frame.bounds,
                                          cornerRadius: 0, label: text, showsLabel: !text.isEmpty)
        label.place(in: CGRect(origin: .zero, size: inner.size), frame: labelFrame)
        if chip.isHidden != label.field.isHidden { chip.isHidden = label.field.isHidden }
        if !chip.isHidden {
            let field = label.field.frame
            let chipFrame = CGRect(x: inner.minX + field.minX - pad, y: inner.minY + field.minY - pad / 2,
                                   width: field.width + pad * 2, height: field.height + pad).integral
            if chip.frame != chipFrame { chip.frame = chipFrame }
            let origin = CGPoint(x: pad, y: pad / 2)
            if label.field.frame.origin != origin { label.field.frame.origin = origin }
        }
        onPlaceChip?()
    }
}
