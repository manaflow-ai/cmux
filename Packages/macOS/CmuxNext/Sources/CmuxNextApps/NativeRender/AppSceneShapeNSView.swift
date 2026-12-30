import AppKit
import CmuxNextDesign

/// `Circle`, `Capsule`, `Rectangle`, `RoundedRectangle` (`cornerRadius`, 4 by default): `fill` and
/// `stroke` (`strokeWidth`, 1 by default) tones; with neither, filled in the secondary tone. `fill` may
/// also be a gradient (``AppSceneGradient``), drawn clipped to the shape. `size`
/// makes it a square of that side; without it, it takes the width it gets and its `frame` height
/// (a shape has no height of its own, so with no frame it draws nothing in a vertical stack).
/// `gradient` paints the fill (or, for a stroked shape, the stroke) with a linear gradient, over a
/// gradient `fill`; `trim` draws part of a stroked outline (a circle's from 12 o'clock, clockwise: a
/// ring gauge); `glow` shines around the drawn outline. Fill, stroke, trim, glow and the outline
/// itself animate with `animation`.
/// `Line` is a stroke along its width: `strokeWidth` thick (1 by default) in `stroke` (the separator ink).
final class AppSceneShapeNSView: AppSceneNodeNSView {
    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct LayoutKey: Equatable {
        let rect: CGRect
        let type: AppSceneNodeType
        let side: CGFloat?
        let isStroked: Bool
        let lineWidth: CGFloat
        let cornerRadius: CGFloat
        let hasFillGradient: Bool
        let hasGradient: Bool
        let gradientAngle: CGFloat?
        let hasGlow: Bool
        let hasTrim: Bool
        let shapeYDown: Bool
        let gradientYDown: Bool
    }

    private struct PaintKey: Equatable {
        let type: AppSceneNodeType
        let stroke: ColorKey?
        let fill: ColorKey?
        let lineFill: ColorKey?
        let trimFrom: CGFloat?
        let trimTo: CGFloat?
        let isStroked: Bool
        let gradientColors: [ColorKey]?
        let fillGradientProp: AppJSON?
        let fillGradientColors: [ColorKey]?
        let fillGradientSize: CGSize
        let fillGradientYDown: Bool
    }

    /// Carries the glow: its shadow follows whatever it draws (the shape, or the masked gradient).
    private let host = CALayer()
    private let shape = CAShapeLayer()
    /// The `gradient`, shown through ``gradientMask`` (the outline's alpha).
    private var gradient: CAGradientLayer?
    private var gradientMask: CAShapeLayer?
    struct OutlineKey: Equatable {
        let isCircle: Bool
        let path: CGRect
        let radius: CGFloat
        let yDown: Bool
        let lineWidth: CGFloat
        let isStroked: Bool
        let needsShadow: Bool
    }
    /// The gradient `fill` (``AppSceneGradient``), masked to the outline; made the first time a node asks for one.
    private var fillGradient: CAGradientLayer?
    private let fillGradientMask = CAShapeLayer()
    private(set) var cachedOutline: (key: OutlineKey, outline: CGPath, shadow: CGPath?)?
    private var cachedLinePath: (size: CGSize, path: CGPath)?
    private var appliedLayoutKey: LayoutKey?
    private var appliedPaintKey: PaintKey?
    var layoutApplyCount = 0
    var paintApplyCount = 0

    private static let shapeActions: [String: any CAAction] = [
        "path": NSNull(), "fillColor": NSNull(), "strokeColor": NSNull(), "bounds": NSNull(),
        "position": NSNull(), "strokeStart": NSNull(), "strokeEnd": NSNull(), "lineWidth": NSNull(),
    ]
    private static let hostActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "shadowPath": NSNull()]
    private static let maskActions: [String: any CAAction] = ["path": NSNull(), "bounds": NSNull(), "position": NSNull(), "strokeStart": NSNull(), "strokeEnd": NSNull()]
    private static let gradientActions: [String: any CAAction] = ["colors": NSNull(), "startPoint": NSNull(), "endPoint": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        shape.actions = Self.shapeActions
        host.actions = Self.hostActions
        fillGradientMask.actions = Self.shapeActions
        host.addSublayer(shape)
        layer?.addSublayer(host)
    }

    override var glowLayer: CALayer? { host }
    override var drawsGradientBackground: Bool { false }
    override var shimmerOutline: CGPath? {
        guard let path = shape.path else { return nil }
        var shift = CGAffineTransform(translationX: host.frame.minX, y: host.frame.minY)
        return path.copy(using: &shift)
    }

    private var side: CGFloat? { node.number("size").map { CGFloat(max(0, $0)) } }
    private var isStroked: Bool { node.props["stroke"]?.stringValue != nil }

    private var lineWidth: CGFloat { CGFloat(max(0, node.number("strokeWidth") ?? 1)) }

    override var contentNaturalWidth: CGFloat? { node.type == .line ? nil : side }
    override func contentHeight(width: CGFloat) -> CGFloat { node.type == .line ? lineWidth : side ?? 0 }

    override func layoutContent(in rect: CGRect) {
        let rawLineWidth = CGFloat(node.number("strokeWidth") ?? 1)
        let cornerRadius = CGFloat(node.number("cornerRadius") ?? 4)
        let gradientSpec = node.gradient
        let key = LayoutKey(
            rect: rect,
            type: node.type,
            side: side,
            isStroked: isStroked,
            lineWidth: rawLineWidth,
            cornerRadius: cornerRadius,
            hasFillGradient: fillGradient != nil,
            hasGradient: gradient != nil,
            gradientAngle: gradientSpec?.angle,
            hasGlow: node.glow != nil,
            hasTrim: node.trim != nil,
            shapeYDown: shape.contentsAreFlipped(),
            gradientYDown: gradient?.contentsAreFlipped() ?? false
        )
        if changeMotion == nil, appliedLayoutKey == key { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        if node.type == .line {
            if host.frame != rect { host.frame = rect }
            if host.shadowPath != nil { host.shadowPath = nil }
            let local = CGRect(origin: .zero, size: rect.size)
            if shape.frame != local { shape.frame = local }
            let linePath: CGPath
            if let cached = cachedLinePath, cached.size == rect.size {
                linePath = cached.path
            } else {
                linePath = CGPath(rect: local, transform: nil)
                cachedLinePath = (rect.size, linePath)
            }
            if shape.path !== linePath { shape.path = linePath }
            if shape.lineWidth != 0 { shape.lineWidth = 0 }
            return
        }
        let box = side.map { CGRect(x: rect.minX, y: rect.midY - $0 / 2, width: $0, height: $0) } ?? rect
        let local = CGRect(origin: .zero, size: box.size)
        animateFrame(host, box)
        animateFrame(shape, local)
        let inset = isStroked ? rawLineWidth / 2 : 0
        let path = local.insetBy(dx: inset, dy: inset)
        let radius: CGFloat = switch node.type {
        case .circle, .capsule: min(path.width, path.height) / 2
        case .roundedRectangle: cornerRadius
        default: 0
        }
        let needsShadow = node.glow != nil && node.trim == nil
        let outlineKey = OutlineKey(isCircle: node.type == .circle, path: path, radius: radius,
                                    yDown: shape.contentsAreFlipped(), lineWidth: rawLineWidth,
                                    isStroked: isStroked, needsShadow: needsShadow)
        let outline: CGPath
        let shadow: CGPath?
        if let cached = cachedOutline, cached.key == outlineKey {
            (outline, shadow) = (cached.outline, cached.shadow)
        } else {
            outline = outlineKey.isCircle
                ? Self.circle(center: CGPoint(x: path.midX, y: path.midY), radius: max(radius, 0), yDown: outlineKey.yDown)
                : CGPath(roundedRect: path, cornerWidth: min(radius, path.width / 2), cornerHeight: min(radius, path.height / 2), transform: nil)
            // An untrimmed glow casts from the outline itself, with no offscreen pass.
            shadow = needsShadow
                ? (isStroked ? outline.copy(strokingWithWidth: rawLineWidth, lineCap: .butt, lineJoin: .miter, miterLimit: 10) : outline) : nil
            cachedOutline = (outlineKey, outline, shadow)
        }
        if shape.path !== outline { animateValue(shape, \.path, "path", outline) }
        if shape.lineWidth != rawLineWidth { shape.lineWidth = rawLineWidth }
        if let fillGradient {
            // The gradient's points depend on the box's shape, so repaint after a resize.
            if fillGradient.frame.size != box.size {
                appliedPaintKey = nil
                needsDisplay = true
            }
            if fillGradient.frame != local { fillGradient.frame = local }
            if fillGradientMask.frame != fillGradient.bounds { fillGradientMask.frame = fillGradient.bounds }
            if fillGradientMask.path !== outline { fillGradientMask.path = outline }
        }
        if let gradient, let gradientMask, let spec = gradientSpec {
            animateFrame(gradient, local)
            if gradientMask.frame != gradient.bounds { gradientMask.frame = gradient.bounds }
            if gradientMask.path !== outline { animateValue(gradientMask, \.path, "path", outline) }
            if gradientMask.lineWidth != rawLineWidth { gradientMask.lineWidth = rawLineWidth }
            let (start, end) = spec.endpoints(yDown: gradient.contentsAreFlipped())
            if gradient.startPoint != start { gradient.startPoint = start }
            if gradient.endPoint != end { gradient.endPoint = end }
        }
        if host.shadowPath !== shadow { host.shadowPath = shadow }
    }

    /// A circle that starts at 12 o'clock and runs clockwise on screen, so `trim` fills like a gauge.
    static func circle(center: CGPoint, radius: CGFloat, yDown: Bool) -> CGPath {
        let path = CGMutablePath()
        // In a +y-down space angles grow clockwise on screen; in a +y-up one, counterclockwise.
        let top: CGFloat = yDown ? -.pi / 2 : .pi / 2
        path.addArc(center: center, radius: radius, startAngle: top, endAngle: top + (yDown ? 2 : -2) * .pi, clockwise: !yDown)
        path.closeSubpath()
        return path
    }

    override func paint() { // theme-scoped
        let stroke = node.props["stroke"]?.sceneColor
        if node.type == .line {
            let lineColor = stroke ?? node.props["fill"]?.sceneColor ?? Palette.separator
            let key = PaintKey(
                type: .line,
                stroke: nil,
                fill: nil,
                lineFill: ColorKey(lineColor),
                trimFrom: nil,
                trimTo: nil,
                isStroked: false,
                gradientColors: nil,
                fillGradientProp: nil,
                fillGradientColors: nil,
                fillGradientSize: .zero,
                fillGradientYDown: false
            )
            if changeMotion == nil, appliedPaintKey == key { return }
            appliedPaintKey = key
            paintApplyCount += 1
            gradient?.isHidden = true
            fillGradient?.isHidden = true
            shape.fillColor = lineColor.cgColor
            shape.strokeColor = nil
            return
        }
        let fill = node.props["fill"]?.sceneColor ?? (stroke == nil ? Palette.textSecondary : .clear)
        let trim = node.trim
        let gradientSpec = node.gradient
        let gradientResolved = gradientSpec?.colors.compactMap(\.sceneColor)
        let fillGradientSpec = gradientSpec == nil ? AppSceneGradient(node.props["fill"]) : nil
        let key = PaintKey(
            type: node.type,
            stroke: stroke.map(ColorKey.init),
            fill: ColorKey(fill),
            lineFill: nil,
            trimFrom: trim?.from,
            trimTo: trim?.to,
            isStroked: isStroked,
            gradientColors: gradientResolved?.map(ColorKey.init),
            fillGradientProp: gradientSpec == nil ? node.props["fill"] : nil,
            fillGradientColors: fillGradientSpec?.colors.map(ColorKey.init),
            fillGradientSize: fillGradient?.bounds.size ?? shape.frame.size,
            fillGradientYDown: fillGradient?.contentsAreFlipped() ?? shape.contentsAreFlipped()
        )
        if changeMotion == nil, appliedPaintKey == key { return }
        appliedPaintKey = key
        paintApplyCount += 1

        paintGradient(spec: gradientSpec, colors: gradientResolved)
        paintFillGradient(spec: fillGradientSpec)
        let painted = gradient == nil
        let fillPainted = painted && fillGradient?.isHidden != false
        animateColor(shape, \.fillColor, "fillColor", fillPainted ? fill.cgColor : (painted ? NSColor.clear.cgColor : nil))
        animateColor(shape, \.strokeColor, "strokeColor", painted ? stroke?.cgColor : nil)
        let trimFrom = trim?.from ?? 0, trimTo = trim?.to ?? 1
        animateNumber(shape, \.strokeStart, "strokeStart", trimFrom)
        animateNumber(shape, \.strokeEnd, "strokeEnd", trimTo)
        if let gradientMask {
            animateNumber(gradientMask, \.strokeStart, "strokeStart", trimFrom)
            animateNumber(gradientMask, \.strokeEnd, "strokeEnd", trimTo)
        }
    }

    /// The `gradient` fill (or stroke, for a stroked shape), through a mask of the outline.
    private func paintGradient(spec: SceneGradient?, colors: [NSColor]?) {
        guard let spec, let colors else {
            if gradient != nil {
                gradient?.removeFromSuperlayer()
                (gradient, gradientMask) = (nil, nil)
                appliedLayoutKey = nil
            }
            return
        }
        let fill = gradient ?? Self.makeGradientLayer()
        let mask = gradientMask ?? CAShapeLayer()
        if gradient == nil {
            fill.masksToBounds = false
            fill.cornerRadius = 0
            mask.actions = Self.maskActions
            mask.path = shape.path
            mask.frame = shape.frame
            mask.lineWidth = shape.lineWidth
            fill.frame = shape.frame
            fill.mask = mask
            let (start, end) = spec.endpoints(yDown: fill.contentsAreFlipped())
            fill.startPoint = start
            fill.endPoint = end
            host.addSublayer(fill)
            (gradient, gradientMask) = (fill, mask)
            appliedLayoutKey = nil
        }
        // The mask's alpha is the outline: an opaque fill, or an opaque stroke on a clear fill.
        mask.fillColor = isStroked ? nil : NSColor.black.cgColor
        mask.strokeColor = isStroked ? NSColor.black.cgColor : nil
        animateColors(fill, colors.map(\.cgColor))
    }

    /// A gradient `fill` (``AppSceneGradient``), shown through a mask of the outline; hidden under a `gradient`.
    private func paintFillGradient(spec: AppSceneGradient?) {
        guard gradient == nil, let spec else {
            fillGradient?.isHidden = true
            return
        }
        let drawn = fillGradient ?? {
            let made = CAGradientLayer()
            made.actions = Self.gradientActions
            fillGradientMask.fillColor = NSColor.black.cgColor
            fillGradientMask.path = shape.path
            fillGradientMask.frame = CGRect(origin: .zero, size: shape.frame.size)
            made.mask = fillGradientMask
            made.frame = shape.frame
            host.insertSublayer(made, below: shape)
            fillGradient = made
            appliedLayoutKey = nil
            return made
        }()
        drawn.isHidden = false
        spec.apply(to: drawn, size: drawn.bounds.size, yDown: drawn.contentsAreFlipped())
    }
}
