import AppKit
import CmuxNextDesign

/// `insertionLine`: a thick rounded caret where the new divider appears
/// (along the strip for a center drop, down a column gap), over a faint
/// tint of the incoming region, with the label in that region.
final class InsertionLineRenderer: DropOverlayRenderer {
    struct UpdateKey: Equatable {
        let target: CGRect
        let region: CGRect
        let zone: DropOverlayZone
        let cornerRadius: CGFloat
        let lineWidth: CGFloat
        let lineLength: CGFloat
        let regionOpacity: Float
    }

    struct TintShapeKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
    }

    struct LineShapeKey: Equatable {
        let caret: CGRect
        let radius: CGFloat
    }

    struct ColorKey: Equatable {
        let fill: CGColor
        let labelInk: CGColor
    }

    let style = DropOverlayStyle.insertionLine
    let view = DropOverlayRenderers.container()
    let tint = DropOverlayRenderers.shape()
    let line = DropOverlayRenderers.shape()
    private let label = DropOverlayLabel()
    private(set) var appliedUpdateKey: UpdateKey?
    private(set) var appliedTintShapeKey: TintShapeKey?
    private(set) var appliedLineShapeKey: LineShapeKey?
    private(set) var appliedColorKey: ColorKey?

    init() {
        view.layer?.addSublayer(tint)
        view.layer?.addSublayer(line)
        view.addSubview(label.field)
    }

    func update(_ frame: DropOverlayFrame) {
        let width = CGFloat(DropOverlayTunables.lineWidth.value)
        let length = CGFloat(DropOverlayTunables.lineLength.value)
        let regionOpacity = Float(DropOverlayTunables.lineRegionOpacity.value)
        let region = frame.zone == .column ? frame.target : frame.region
        let key = UpdateKey(target: frame.target, region: region, zone: frame.zone, cornerRadius: frame.cornerRadius,
                            lineWidth: width, lineLength: length, regionOpacity: regionOpacity)
        if appliedUpdateKey != key || tint.path == nil || line.path == nil {
            let caret = DropOverlayGeometry.insertionLine(region: region, zone: frame.zone, width: width, length: length)
            let tintKey = TintShapeKey(target: frame.target, cornerRadius: frame.cornerRadius)
            let lineKey = LineShapeKey(caret: caret, radius: width / 2)
            Motion.panes.transaction(nil) {
                if appliedTintShapeKey != tintKey || tint.path == nil {
                    tint.path = DropOverlayGeometry.roundedRect(frame.target, frame.cornerRadius)
                    appliedTintShapeKey = tintKey
                }
                if tint.opacity != regionOpacity { tint.opacity = regionOpacity }
                if appliedLineShapeKey != lineKey || line.path == nil {
                    line.path = DropOverlayGeometry.roundedRect(caret, width / 2)
                    appliedLineShapeKey = lineKey
                }
            }
            appliedUpdateKey = key
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let fillCG = Palette.tunable(DropOverlayTunables.color.value).cgColor
            let labelColor = Palette.textPrimary
            let key = ColorKey(fill: fillCG, labelInk: labelColor.cgColor)
            guard appliedColorKey != key else { return }
            if tint.fillColor != fillCG { tint.fillColor = fillCG }
            if line.fillColor != fillCG { line.fillColor = fillCG }
            label.applyTheme(labelColor)
            appliedColorKey = key
        }
    }
}

/// `hairline`, `dashed` and `corners`: one stroked path around the target
/// in the line color, and the label. No fill, no glass.
final class StrokeRenderer: DropOverlayRenderer {
    struct UpdateKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
        let width: CGFloat
        let cornerLength: CGFloat
        let dashLength: Double
        let dashGap: Double
        let opacity: Float
    }

    struct ShapeKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
        let width: CGFloat
        let cornerLength: CGFloat
    }

    struct DashKey: Equatable {
        let length: Double
        let gap: Double
    }

    struct ColorKey: Equatable {
        let stroke: CGColor
        let labelInk: CGColor
    }

    let style: DropOverlayStyle
    let view = DropOverlayRenderers.container()
    let stroke = DropOverlayRenderers.shape()
    private let label = DropOverlayLabel()
    private(set) var appliedUpdateKey: UpdateKey?
    private(set) var appliedShapeKey: ShapeKey?
    private(set) var appliedDashKey: DashKey?
    private(set) var appliedColorKey: ColorKey?

    init(style: DropOverlayStyle) {
        self.style = style
        stroke.fillColor = nil
        stroke.lineCap = .round
        stroke.lineJoin = .round
        view.layer?.addSublayer(stroke)
        view.addSubview(label.field)
    }

    private var devicePixel: CGFloat { 1 / max(view.window?.backingScaleFactor ?? 2, 1) }

    func update(_ frame: DropOverlayFrame) {
        let width: CGFloat
        let cornerLength: CGFloat
        let dashLength: Double
        let dashGap: Double
        let opacity: Float
        switch style {
        case .dashed:
            width = CGFloat(DropOverlayTunables.dashWidth.value)
            cornerLength = 0
            dashLength = DropOverlayTunables.dashLength.value
            dashGap = DropOverlayTunables.dashGap.value
            opacity = 1
        case .corners:
            width = CGFloat(DropOverlayTunables.cornerWidth.value)
            cornerLength = CGFloat(DropOverlayTunables.cornerLength.value)
            dashLength = 0
            dashGap = 0
            opacity = 1
        default:
            let tuned = CGFloat(DropOverlayTunables.hairlineWidth.value)
            width = tuned > 0 ? tuned : devicePixel
            cornerLength = 0
            dashLength = 0
            dashGap = 0
            opacity = Float(DropOverlayTunables.hairlineOpacity.value)
        }
        let key = UpdateKey(target: frame.target, cornerRadius: frame.cornerRadius, width: width,
                            cornerLength: cornerLength, dashLength: dashLength, dashGap: dashGap, opacity: opacity)
        if appliedUpdateKey != key || stroke.path == nil {
            let shapeKey = ShapeKey(target: frame.target, cornerRadius: frame.cornerRadius, width: width, cornerLength: cornerLength)
            Motion.panes.transaction(nil) {
                if stroke.lineWidth != width { stroke.lineWidth = width }
                if appliedShapeKey != shapeKey || stroke.path == nil {
                    let inset = frame.target.insetBy(dx: width / 2, dy: width / 2)
                    stroke.path = style == .corners
                        ? DropOverlayGeometry.bracketsPath(inset, length: cornerLength)
                        : DropOverlayGeometry.roundedRect(inset, frame.cornerRadius)
                    appliedShapeKey = shapeKey
                }
                if style == .dashed {
                    let dashKey = DashKey(length: dashLength, gap: dashGap)
                    if appliedDashKey != dashKey || stroke.lineDashPattern == nil {
                        stroke.lineDashPattern = [NSNumber(value: dashLength), NSNumber(value: dashGap)]
                        appliedDashKey = dashKey
                    }
                } else if stroke.lineDashPattern != nil {
                    stroke.lineDashPattern = nil
                    appliedDashKey = nil
                }
                if stroke.opacity != opacity { stroke.opacity = opacity }
            }
            appliedUpdateKey = key
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let strokeCG = Palette.tunable(DropOverlayTunables.color.value).cgColor
            let labelColor = Palette.textPrimary
            let key = ColorKey(stroke: strokeCG, labelInk: labelColor.cgColor)
            guard appliedColorKey != key else { return }
            if stroke.strokeColor != strokeCG { stroke.strokeColor = strokeCG }
            label.applyTheme(labelColor)
            appliedColorKey = key
        }
    }
}
