import AppKit
import CmuxNextDesign

/// `insertionLine`: a thick rounded caret where the new divider appears
/// (along the strip for a center drop, down a column gap), over a faint
/// tint of the incoming region, with the label in that region.
final class InsertionLineRenderer: DropOverlayRenderer {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct UpdateKey: Equatable {
        let target: CGRect
        let region: CGRect
        let zone: DropOverlayZone
        let cornerRadius: CGFloat
        let width: CGFloat
        let length: CGFloat
        let opacity: Float
    }

    private struct ThemeKey: Equatable {
        let tint: ColorKey
        let text: ColorKey
    }

    let style = DropOverlayStyle.insertionLine
    let view = DropOverlayRenderers.container()
    private let tint = DropOverlayRenderers.shape()
    private let line = DropOverlayRenderers.shape()
    private let label = DropOverlayLabel()
    private var lastUpdateKey: UpdateKey?
    private var appliedThemeKey: ThemeKey?
    var onUpdateGeometry: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

    init() {
        view.layer?.addSublayer(tint)
        view.layer?.addSublayer(line)
        view.addSubview(label.field)
    }

    func update(_ frame: DropOverlayFrame) {
        let width = CGFloat(DropOverlayTunables.lineWidth.value)
        let length = CGFloat(DropOverlayTunables.lineLength.value)
        let opacity = Float(DropOverlayTunables.lineRegionOpacity.value)
        let region = frame.zone == .column ? frame.target : frame.region
        let key = UpdateKey(target: frame.target, region: region, zone: frame.zone, cornerRadius: frame.cornerRadius,
                            width: width, length: length, opacity: opacity)
        if lastUpdateKey != key {
            lastUpdateKey = key
            let caret = DropOverlayGeometry.insertionLine(region: region, zone: frame.zone, width: width, length: length)
            Motion.panes.transaction(nil) {
                tint.path = DropOverlayGeometry.roundedRect(frame.target, frame.cornerRadius)
                tint.opacity = opacity
                line.path = DropOverlayGeometry.roundedRect(caret, width / 2)
            }
            onUpdateGeometry?()
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let color = Palette.tunable(DropOverlayTunables.color.value)
            let textPrimary = Palette.textPrimary
            let key = ThemeKey(tint: ColorKey(color), text: ColorKey(textPrimary))
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            let cgColor = color.cgColor
            tint.fillColor = cgColor
            line.fillColor = cgColor
            label.applyTheme(textPrimary)
            onApplyTheme?()
        }
    }
}

/// `hairline`, `dashed` and `corners`: one stroked path around the target
/// in the line color, and the label. No fill, no glass.
final class StrokeRenderer: DropOverlayRenderer {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct UpdateKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
        let width: CGFloat
        let dashLength: Double
        let dashGap: Double
        let cornerLength: CGFloat
        let opacity: Float
    }

    private struct ThemeKey: Equatable {
        let stroke: ColorKey
        let text: ColorKey
    }

    let style: DropOverlayStyle
    let view = DropOverlayRenderers.container()
    private let stroke = DropOverlayRenderers.shape()
    private let label = DropOverlayLabel()
    private var lastUpdateKey: UpdateKey?
    private var appliedThemeKey: ThemeKey?
    var onUpdateGeometry: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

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
        let width: CGFloat = switch style {
        case .dashed: CGFloat(DropOverlayTunables.dashWidth.value)
        case .corners: CGFloat(DropOverlayTunables.cornerWidth.value)
        default:
            {
                let tuned = CGFloat(DropOverlayTunables.hairlineWidth.value)
                return tuned > 0 ? tuned : devicePixel
            }()
        }
        let dashLength = style == .dashed ? DropOverlayTunables.dashLength.value : 0
        let dashGap = style == .dashed ? DropOverlayTunables.dashGap.value : 0
        let cornerLength = style == .corners ? CGFloat(DropOverlayTunables.cornerLength.value) : 0
        let opacity: Float = style == .hairline ? Float(DropOverlayTunables.hairlineOpacity.value) : 1
        let key = UpdateKey(target: frame.target, cornerRadius: frame.cornerRadius, width: width,
                            dashLength: dashLength, dashGap: dashGap, cornerLength: cornerLength, opacity: opacity)
        if lastUpdateKey != key {
            lastUpdateKey = key
            let inset = frame.target.insetBy(dx: width / 2, dy: width / 2)
            let path: CGPath = style == .corners
                ? DropOverlayGeometry.bracketsPath(inset, length: cornerLength)
                : DropOverlayGeometry.roundedRect(inset, frame.cornerRadius)
            Motion.panes.transaction(nil) {
                stroke.lineWidth = width
                stroke.path = path
                stroke.lineDashPattern = style == .dashed ? [NSNumber(value: dashLength), NSNumber(value: dashGap)] : nil
                stroke.opacity = opacity
            }
            onUpdateGeometry?()
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let color = Palette.tunable(DropOverlayTunables.color.value)
            let textPrimary = Palette.textPrimary
            let key = ThemeKey(stroke: ColorKey(color), text: ColorKey(textPrimary))
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            stroke.strokeColor = color.cgColor
            label.applyTheme(textPrimary)
            onApplyTheme?()
        }
    }
}
