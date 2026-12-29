public import AppKit
public import CmuxNextHostPressure

/// The host's pressure gauges (RFD 0182 B10), one component for every pressure the verdict carries:
/// CPU, memory, and tokens, cache and Mac slots where acpmux has a reading. Rust computes each gauge
/// (cmux-host-budget `gauges.rs`: percent, level and its numbers); this only draws them, in one of
/// three design versions (`hostPressure.gauges`, off by default).
public final class HostPressureGaugesView: NSStackView {
    public init(gauges: [HostPressureGauge], style: HostPressureGaugeStyle, width: CGFloat, theme: HostPressureGaugeTheme = .default) {
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = style == .compact ? theme.space1 : theme.space2
        setAccessibilityIdentifier("cmux.hostPressure.gauges")
        switch style {
        case .off: break
        case .bars, .meters:
            // Every row's percent column is as wide as the widest percent, so "1,217%" shows whole and the bars
            // still line up (a fixed 44 pt cut a CPU at 1,217% to "1,21…").
            let percentWidth = max(gauges.map { Self.percentWidth($0.percent, theme: theme) }.max() ?? 0, 44)
            for gauge in gauges {
                addArrangedSubview(Self.row(gauge, segmented: style == .meters, width: width, percentWidth: percentWidth, theme: theme))
            }
        case .compact:
            // Three chips a line: five gauges fit in two lines of the popover's width.
            for start in stride(from: 0, to: gauges.count, by: 3) {
                let line = NSStackView(views: gauges[start ..< min(start + 3, gauges.count)].map { Self.chip($0, theme: theme) })
                line.spacing = theme.space1
                addArrangedSubview(line)
            }
        }
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The name, the bar and its percent on one line; the numbers behind it under the bar.
    private static func row(_ gauge: HostPressureGauge, segmented: Bool, width: CGFloat, percentWidth: CGFloat, theme: HostPressureGaugeTheme) -> NSView {
        let name = label(HostPressureGaugeStrings.name(gauge.kind), font: theme.captionFont, ink: .secondary, theme: theme)
        let percent = label(percentText(gauge.percent), font: theme.captionDigitsFont, ink: .primary, theme: theme, alignment: .right)
        let bar = HostPressureGaugeBar(gauge: gauge, segments: segmented ? 10 : 0, theme: theme)
        let detail = label(gauge.detail, font: theme.captionFont, ink: .tertiary, theme: theme)
        let grid = NSGridView(views: [[name, bar, percent], [NSView(), detail, NSView()]])
        grid.columnSpacing = theme.space2
        grid.rowSpacing = 0
        grid.rowAlignment = .none
        grid.row(at: 0).yPlacement = .center
        let nameWidth: CGFloat = 72
        grid.column(at: 0).width = nameWidth
        grid.column(at: 2).width = percentWidth
        grid.column(at: 2).xPlacement = .trailing
        grid.column(at: 1).width = width - nameWidth - percentWidth - 2 * grid.columnSpacing
        grid.cell(atColumnIndex: 1, rowIndex: 1).xPlacement = .leading
        grid.setAccessibilityElement(true)
        grid.setAccessibilityLabel("\(HostPressureGaugeStrings.name(gauge.kind)) \(percentText(gauge.percent)), \(gauge.detail)")
        grid.setAccessibilityIdentifier("cmux.hostPressure.gauge.\(gauge.kind)")
        return grid
    }

    /// "CPU 80%": the name in secondary ink and the percent in its level's color.
    private static func chip(_ gauge: HostPressureGauge, theme: HostPressureGaugeTheme) -> NSView {
        let name = label(HostPressureGaugeStrings.name(gauge.kind), font: theme.captionFont, ink: .secondary, theme: theme)
        let level = gauge.level
        let value = label(percentText(gauge.percent), font: theme.captionDigitsFont, ink: .primary, theme: theme, color: { theme.levelColor(level) })
        let chip = HostPressureGaugeChip(views: [name, value], theme: theme)
        theme.setToolTip(chip, gauge.detail)
        chip.setAccessibilityElement(true)
        chip.setAccessibilityLabel("\(HostPressureGaugeStrings.name(gauge.kind)) \(percentText(gauge.percent)), \(gauge.detail)")
        chip.setAccessibilityIdentifier("cmux.hostPressure.gauge.\(gauge.kind)")
        return chip
    }

    /// The width the row's percent label needs for this percent, its text field insets included.
    static func percentWidth(_ percent: Double, theme: HostPressureGaugeTheme = .default) -> CGFloat {
        ceil(label(percentText(percent), font: theme.captionDigitsFont, ink: .primary, theme: theme).fittingSize.width)
    }

    static func percentText(_ percent: Double) -> String {
        (percent / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    private static func label(_ text: String, font: NSFont, ink: HostPressureGaugeTheme.Ink, theme: HostPressureGaugeTheme, alignment: NSTextAlignment = .natural, color: (() -> NSColor)? = nil) -> NSView {
        theme.makeLabel(text, font, ink, alignment, color)
    }
}

/// A gauge's track and fill (`segments` 0: one bar; else that many cells), in its level's color.
/// Colors are read in `updateLayer`, so a theme change repaints it.
final class HostPressureGaugeBar: NSView {
    static let height: CGFloat = 6
    private let fraction: CGFloat
    private let level: String
    private let segments: Int
    private let fills: [CALayer]
    struct BarPaintKey: Equatable {
        let size: CGSize
        let track: CGColor
        let fill: CGColor
    }

    private let theme: HostPressureGaugeTheme
    private var lastLayoutSize: CGSize?
    private(set) var appliedBarPaintKey: BarPaintKey?

    init(gauge: HostPressureGauge, segments: Int, theme: HostPressureGaugeTheme) {
        self.theme = theme
        fraction = CGFloat(min(max(gauge.percent / 100, 0), 1))
        level = gauge.level
        self.segments = segments
        let cornerRadius: CGFloat = segments == 0 ? Self.height / 2 : 1.5
        let fillActions: [String: any CAAction] = [
            "bounds": NSNull(), "position": NSNull(), "frame": NSNull(),
            "backgroundColor": NSNull(), "cornerRadius": NSNull(),
        ]
        fills = (0 ..< max(segments, 1) * 2).map { _ in
            let sub = CALayer()
            sub.actions = fillActions
            sub.cornerRadius = cornerRadius
            return sub
        }
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        fills.forEach { layer?.addSublayer($0) }
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: Self.height).isActive = true
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func layout() {
        super.layout()
        if lastLayoutSize != bounds.size {
            lastLayoutSize = bounds.size
            needsDisplay = true
        }
    }

    override func updateLayer() {
        let (track, fill) = theme.barColors(self, level)
        let key = BarPaintKey(size: bounds.size, track: track, fill: fill)
        if appliedBarPaintKey == key { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        if segments == 0 {
            // fills[0] the track, fills[1] the fill.
            let fillFrame = CGRect(x: 0, y: 0, width: (bounds.width * fraction).rounded(), height: bounds.height)
            if fills[0].frame != bounds { fills[0].frame = bounds }
            if fills[1].frame != fillFrame { fills[1].frame = fillFrame }
            if fills[0].backgroundColor != track { fills[0].backgroundColor = track }
            if fills[1].backgroundColor != fill { fills[1].backgroundColor = fill }
            appliedBarPaintKey = key
            return
        }
        // Each cell: one track layer, and its fill layer drawn when the gauge reaches it.
        let gap: CGFloat = 2
        let cell = (bounds.width - gap * CGFloat(segments - 1)) / CGFloat(segments)
        let lit = Int((fraction * CGFloat(segments)).rounded(.up))
        for index in 0 ..< segments {
            let frame = CGRect(x: CGFloat(index) * (cell + gap), y: 0, width: max(cell, 0), height: bounds.height)
            let (back, front) = (fills[2 * index], fills[2 * index + 1])
            if back.frame != frame { back.frame = frame }
            if front.frame != frame { front.frame = frame }
            if back.backgroundColor != track { back.backgroundColor = track }
            let frontColor: CGColor? = index < lit ? fill : nil
            if front.backgroundColor != frontColor { front.backgroundColor = frontColor }
        }
        appliedBarPaintKey = key
    }
}

/// A compact gauge: its name and percent on the theme's group fill.
final class HostPressureGaugeChip: NSStackView {
    private let theme: HostPressureGaugeTheme
    private(set) var appliedFillColor: CGColor?
    init(views: [NSView], theme: HostPressureGaugeTheme) {
        self.theme = theme
        super.init(frame: .zero)
        setViews(views, in: .leading)
        spacing = theme.space1
        edgeInsets = NSEdgeInsets(top: 2, left: theme.space2, bottom: 2, right: theme.space2)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        let radius = bounds.height / 2
        let fill = theme.chipFill(self)
        let radiusChanged = layer?.cornerRadius != radius
        let fillChanged = appliedFillColor != fill || layer?.backgroundColor != fill
        guard radiusChanged || fillChanged else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if radiusChanged { layer?.cornerRadius = radius }
        if fillChanged {
            layer?.backgroundColor = fill
            appliedFillColor = fill
        }
        CATransaction.commit()
    }
}
