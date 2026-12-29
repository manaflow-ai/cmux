public import AppKit

/// The trailing mark of a hover card row (`HoverCardAccessory`), drawn in layers in the card's
/// theme: an 8 pt dot, a 13 pt ring with its percentage, or up to 12 bars 11 pt high.
@MainActor
public final class HoverCardAccessoryView: NSView {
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
        let bounds: NSRect
        let accessory: HoverCardAccessory?
        let percentText: String
        let percentFont: NSFont?
        let space1: CGFloat
    }

    private struct ColorsKey: Equatable {
        let mode: UInt8
        let markFill: ColorKey?
        let markStroke: ColorKey?
        let trackStroke: ColorKey?
        let labelColor: ColorKey
    }

    public static let maxBars = 12
    public static let dotSize: CGFloat = 8
    private static let ringSize: CGFloat = 13
    private static let ringWidth: CGFloat = 2
    private static let barWidth: CGFloat = 2
    private static let barGap: CGFloat = 1
    private static let barsHeight: CGFloat = 11

    private let track = CAShapeLayer()
    private let mark = CAShapeLayer()
    public let percentLabel = ChromeLabel(labelWithString: "")
    private(set) var cachedPercentSize: (text: String, font: NSFont?, size: NSSize)?
    private var appliedLayoutKey: LayoutKey?
    private var appliedColorsKey: ColorsKey?
    var layoutApplyCount = 0
    var colorsApplyCount = 0
    /// The row's text: on a first-baseline row the mark centers on its first line's capitals.
    public weak var line: (any ShownText)?

    public var accessory: HoverCardAccessory? {
        didSet {
            guard accessory != oldValue else { return }
            invalidateIntrinsicContentSize()
            needsLayout = true
            let nextText = accessory?.label ?? ""
            if percentLabel.stringValue != nextText { percentLabel.stringValue = nextText }
            let hidePercent = accessory?.label == nil
            if percentLabel.isHidden != hidePercent { percentLabel.isHidden = hidePercent }
            applyColors()
        }
    }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        let noActions: [String: any CAAction] = [
            "bounds": NSNull(), "position": NSNull(), "path": NSNull(),
            "fillColor": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull(),
        ]
        for shape in [track, mark] {
            shape.fillColor = nil
            shape.lineCap = .round
            shape.actions = noActions
            layer?.addSublayer(shape)
        }
        percentLabel.font = Typography.system(.monospacedDigit, size: Typography.caption.pointSize, weight: .regular)
        percentLabel.isHidden = true
        addSubview(percentLabel)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The mark's own width (the ring adds its percentage).
    public override var intrinsicContentSize: NSSize {
        switch accessory {
        case .dot?: NSSize(width: Self.dotSize, height: Self.dotSize)
        case .ring?:
            NSSize(width: Self.ringSize + Metrics.space1 + percentSize.width, height: Self.ringSize)
        case .bars?: NSSize(width: CGFloat(Self.maxBars) * (Self.barWidth + Self.barGap) - Self.barGap, height: Self.barsHeight)
        case nil: NSSize(width: 0, height: 0)
        }
    }

    public override var firstBaselineOffsetFromTop: CGFloat {
        guard let font = line?.font else { return super.firstBaselineOffsetFromTop }
        return font.iconBaselineOffsetFromTop(iconHeight: intrinsicContentSize.height)
    }

    /// The percentage's natural size, rounded up so its last digit is never clipped.
    private var percentSize: NSSize {
        let text = percentLabel.stringValue
        let font = percentLabel.font
        if let cached = cachedPercentSize, cached.text == text, cached.font == font {
            return cached.size
        }
        let size = percentLabel.attributedStringValue.size()
        let rounded = NSSize(width: ceil(size.width) + 2, height: ceil(size.height))
        cachedPercentSize = (text, font, rounded)
        return rounded
    }

    public override func layout() {
        super.layout()
        let key = LayoutKey(
            bounds: bounds,
            accessory: accessory,
            percentText: percentLabel.stringValue,
            percentFont: percentLabel.font,
            space1: Metrics.space1
        )
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        track.frame = bounds
        mark.frame = bounds
        let midY = bounds.midY
        track.path = nil
        mark.path = nil
        switch accessory {
        case .dot?:
            mark.path = CGPath(ellipseIn: CGRect(x: 0, y: midY - Self.dotSize / 2, width: Self.dotSize, height: Self.dotSize), transform: nil)
        case .ring(let fraction, _)?:
            let center = CGPoint(x: Self.ringSize / 2, y: midY)
            let radius = (Self.ringSize - Self.ringWidth) / 2
            track.path = CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: 2 * radius, height: 2 * radius), transform: nil)
            let arc = CGMutablePath()
            // From the top, clockwise on screen (y grows up, so the angle falls).
            let start = CGFloat.pi / 2
            arc.addArc(center: center, radius: radius, startAngle: start,
                       endAngle: start - 2 * .pi * CGFloat(min(max(fraction, 0), 1)), clockwise: true)
            mark.path = arc
            let size = percentSize
            let labelFrame = CGRect(x: Self.ringSize + Metrics.space1, y: midY - size.height / 2, width: size.width, height: size.height)
            if percentLabel.frame != labelFrame { percentLabel.frame = labelFrame }
        case .bars(let samples, _)?:
            // Bars stand on one baseline (the view is not flipped: y grows up), newest on the right.
            let path = CGMutablePath()
            let baseline = midY - Self.barsHeight / 2
            for (index, sample) in samples.suffix(Self.maxBars).enumerated() {
                let height = max(1, Self.barsHeight * CGFloat(min(max(sample, 0), 1)))
                let x = CGFloat(Self.maxBars - min(samples.count, Self.maxBars) + index) * (Self.barWidth + Self.barGap)
                path.addRect(CGRect(x: x, y: baseline, width: Self.barWidth, height: height))
            }
            mark.path = path
        case nil:
            break
        }
    }

    public func applyColors() {
        var didApply = false
        performWithTheme {
            let tone = accessory?.tone.color ?? Palette.textSecondary
            let labelColor = Palette.textSecondary
            let mode: UInt8
            let markFill: NSColor?
            let markStroke: NSColor?
            let trackStroke: NSColor?
            switch accessory {
            case .dot?, .bars?:
                mode = 1
                markFill = tone
                markStroke = nil
                trackStroke = nil
            case .ring?:
                mode = 2
                markFill = nil
                markStroke = tone
                trackStroke = Palette.textTertiary.withAlphaComponent(0.35)
            case nil:
                mode = 0
                markFill = nil
                markStroke = nil
                trackStroke = nil
            }
            let key = ColorsKey(
                mode: mode,
                markFill: markFill.map(ColorKey.init),
                markStroke: markStroke.map(ColorKey.init),
                trackStroke: trackStroke.map(ColorKey.init),
                labelColor: ColorKey(labelColor)
            )
            guard appliedColorsKey != key else { return }
            appliedColorsKey = key
            colorsApplyCount += 1
            didApply = true

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            switch accessory {
            case .dot?, .bars?:
                mark.fillColor = markFill?.cgColor
                mark.strokeColor = nil
                track.strokeColor = nil
            case .ring?:
                mark.fillColor = nil
                mark.strokeColor = markStroke?.cgColor
                mark.lineWidth = Self.ringWidth
                track.strokeColor = trackStroke?.cgColor
                track.lineWidth = Self.ringWidth
            case nil:
                break
            }
            CATransaction.commit()
            percentLabel.textColor = labelColor
        }
        if didApply { needsLayout = true }
    }
}
