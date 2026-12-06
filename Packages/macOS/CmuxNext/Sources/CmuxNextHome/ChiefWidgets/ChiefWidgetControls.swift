#if DEBUG
import AppKit
import CmuxHomeCore

/// DEBUG ONLY (Chief Widgets Gallery): the card's controls. Small-radius rectangles, never capsules
/// (cmux's UI rule); the accent only on the primary button and a picked option.

/// One button of the bar. Primary: the accent fill. Destructive: the danger fill. Secondary: text only.
@MainActor
func cwButton(_ action: ChiefWidgetAction, ink: ChiefWidgetInk, send: @escaping @MainActor (String) -> Void) -> NSView {
    if action.isBig { return cwBigButton(action, ink: ink, send: send) }
    let filled = action.role != .secondary
    let color: NSColor = switch action.role {
    case .primary: ink.accent
    case .destructive: ink.tone(.danger)
    case .secondary: .clear
    }
    let textColor = filled ? ink.onAccent : ink.text
    var parts: [NSView] = []
    if let symbol = action.glyph(faceID: false) {
        parts.append(cwSymbol(symbol, filled ? textColor : ink.secondary, size: 12, weight: .semibold))
    }
    parts.append(cwLabel(action.label, filled ? ink.bodyStrong : ink.body, textColor))
    let row = cwRowStack(parts, spacing: 5)
    let box = cwBox(row, fill: filled ? color : ink.well, radius: ChiefWidgetMetrics.controlRadius,
                    padding: NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12))
    box.heightAnchor.constraint(greaterThanOrEqualToConstant: 28).isActive = true
    return cwClickable(box, action: action, send: send)
}

/// The big button, as a pull request's "Open dev build": full width, the glyph, what it does in bold, exactly
/// what it opens or touches under it, and an arrow when it goes somewhere.
@MainActor
func cwBigButton(_ action: ChiefWidgetAction, ink: ChiefWidgetInk, send: @escaping @MainActor (String) -> Void) -> NSView {
    let fill = action.role == .destructive ? ink.tone(.danger) : ink.accent
    var parts: [NSView] = []
    if let symbol = action.glyph(faceID: false) { parts.append(cwSymbol(symbol, ink.onAccent, size: 16, weight: .semibold)) }
    var words: [NSView] = [cwLabel(action.label, ink.bodyStrong, ink.onAccent)]
    if let detail = action.detail { words.append(CWPhraseLines(detail, font: ink.detail, color: ink.onAccent.withAlphaComponent(0.78))) }
    parts.append(cwColumn(words, spacing: 1, fill: false))
    parts.append(cwSpacer())
    if action.opens { parts.append(cwSymbol("arrow.up.right", ink.onAccent.withAlphaComponent(0.85), size: 12, weight: .bold)) }
    let row = cwRowStack(parts, spacing: 10)
    let box = cwBox(row, fill: fill, radius: ChiefWidgetMetrics.controlRadius + 2,
                    padding: NSEdgeInsets(top: 9, left: 14, bottom: 9, right: 14))
    box.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
    return cwClickable(box, action: action, send: send)
}

@MainActor
private func cwClickable(_ box: NSView, action: ChiefWidgetAction, send: @escaping @MainActor (String) -> Void) -> NSView {
    let area = CWClickArea(box) { send(action.reply) }
    area.setAccessibilityRole(.button)
    area.setAccessibilityLabel([action.label, action.detail].compactMap(\.self).joined(separator: ", "))
    area.setAccessibilityIdentifier("chiefWidget.action.\(action.id)")
    return area
}

/// A big button's detail line, broken only between its " · " phrases: at each width it shows
/// ``ChiefWidgetPhrases/pick(_:maxLines:width:measure:)``, each line on one line that never wraps, so
/// "built 4 min ago" is never split. It asks for the one-line width and gives way when the card is narrower.
final class CWPhraseLines: NSView {
    private let detail: String
    private let font: NSFont
    private let color: NSColor
    private let stack = NSStackView()
    private var shown: [String] = []

    init(_ detail: String, font: NSFont, color: NSColor) {
        self.detail = detail
        self.font = font
        self.color = color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor), stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor), stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultHigh, for: .horizontal)
        show(ChiefWidgetPhrases.layouts(detail).first ?? [])
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var intrinsicContentSize: NSSize {
        NSSize(width: ceil(measure(ChiefWidgetPhrases.layouts(detail).first?.first ?? "")), height: NSView.noIntrinsicMetric)
    }

    override func layout() {
        let picked = ChiefWidgetPhrases.pick(detail, width: Double(bounds.width)) { Double(self.measure($0)) }
        if picked != shown { show(picked) }
        super.layout()
    }

    /// The line's width as a label draws it: the text plus the label cell's 2 pt inset on each side.
    private func measure(_ line: String) -> CGFloat { ceil((line as NSString).size(withAttributes: [.font: font]).width) + 4 }

    private func show(_ lines: [String]) {
        shown = lines
        stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for line in lines { stack.addArrangedSubview(cwLabel(line, font, color)) }
    }
}

/// A segmented pick: a quiet track, the picked segment on a lifted lens.
final class CWSegmented: NSView {
    private let group: ChiefWidgetOptionGroup
    private let ink: ChiefWidgetInk
    private var picked: String?

    init(_ group: ChiefWidgetOptionGroup, ink: ChiefWidgetInk, compact: Bool = false) {
        self.group = group
        self.ink = ink
        picked = group.picked.first
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        rebuild(compact: compact)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    private func rebuild(compact: Bool) {
        subviews.forEach { $0.removeFromSuperview() }
        let segments: [NSView] = group.options.map { option in
            let on = option.id == picked
            let label = cwLabel(option.label, on ? ink.bodyStrong : ink.body, on ? ink.text : ink.secondary)
            label.alignment = .center
            let lens = cwBox(label, fill: on ? ink.lens : .clear, radius: ChiefWidgetMetrics.controlRadius - 2,
                             padding: NSEdgeInsets(top: 3, left: compact ? 8 : 10, bottom: 3, right: compact ? 8 : 10),
                             stroke: on && !ink.dark ? NSColor.black.withAlphaComponent(0.07) : nil)
            return CWClickArea(lens) { [weak self] in
                self?.picked = option.id
                self?.rebuild(compact: compact)
            }
        }
        let track = cwBox(cwStack(segments, .horizontal, spacing: 2, fill: !compact), fill: ink.well,
                          radius: ChiefWidgetMetrics.controlRadius, padding: NSEdgeInsets(top: 2, left: 2, bottom: 2, right: 2))
        addSubview(track)
        NSLayoutConstraint.activate([
            track.topAnchor.constraint(equalTo: topAnchor), track.leadingAnchor.constraint(equalTo: leadingAnchor),
            track.trailingAnchor.constraint(equalTo: trailingAnchor), track.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

/// A line of chips: each a small rectangle; the picked one in the accent's tint.
@MainActor
func cwChips(_ group: ChiefWidgetOptionGroup, ink: ChiefWidgetInk) -> NSView {
    let chips: [NSView] = group.options.map { option in
        let on = group.picked.contains(option.id)
        let label = cwLabel(option.label, ink.caption, on ? ink.accent : ink.text)
        return cwBox(label, fill: on ? ink.accent.withAlphaComponent(ink.dark ? 0.24 : 0.12) : ink.well,
                     radius: ChiefWidgetMetrics.chipRadius, padding: NSEdgeInsets(top: 3, left: 8, bottom: 3, right: 8))
    }
    return cwRowStack(chips, spacing: 6)
}

/// A radio or a checkbox glyph.
@MainActor
func cwCheck(on: Bool, many: Bool, ink: ChiefWidgetInk) -> NSView {
    let name = switch (many, on) {
    case (true, true): "checkmark.square.fill"
    case (true, false): "square"
    case (false, true): "largecircle.fill.circle"
    case (false, false): "circle"
    }
    return cwSymbol(name, on ? ink.accent : ink.tertiary, size: 14, weight: .regular)
}

/// A thin bar: the track in the well color, the fill in the tone (or the text color when neutral).
final class CWBar: NSView {
    private let fraction: Double?
    private let fillColor: NSColor
    private let track: NSColor

    init(fraction: Double?, fill: NSColor, track: NSColor) {
        self.fraction = fraction
        fillColor = fill
        self.track = track
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        heightAnchor.constraint(equalToConstant: 5).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        let radius = bounds.height / 2
        track.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        // Indeterminate (queued): a short segment at the start, drawn still.
        let width = fraction.map { bounds.width * min(max($0, 0), 1) } ?? bounds.width * 0.18
        guard width > 0 else { return }
        fillColor.withAlphaComponent(fraction == nil ? 0.45 : 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: max(width, bounds.height), height: bounds.height),
                     xRadius: radius, yRadius: radius).fill()
    }
}

/// A small trend line of recent values.
final class CWSpark: NSView {
    private let values: [Double]
    private let color: NSColor

    init(_ values: [Double], color: NSColor) {
        self.values = values
        self.color = color
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 56), heightAnchor.constraint(equalToConstant: 18)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func draw(_ dirtyRect: NSRect) {
        guard values.count > 1, let low = values.min(), let high = values.max() else { return }
        let span = max(high - low, 0.0001)
        let inset = bounds.insetBy(dx: 1.5, dy: 2)
        let path = NSBezierPath()
        for (index, value) in values.enumerated() {
            let point = NSPoint(x: inset.minX + inset.width * CGFloat(index) / CGFloat(values.count - 1),
                                y: inset.minY + inset.height * CGFloat((value - low) / span))
            index == 0 ? path.move(to: point) : path.line(to: point)
        }
        path.lineWidth = 1.5
        path.lineCapStyle = .round
        path.lineJoinStyle = .round
        color.setStroke()
        path.stroke()
        if let last = values.last {
            let point = NSPoint(x: inset.maxX, y: inset.minY + inset.height * CGFloat((last - low) / span))
            color.setFill()
            NSBezierPath(ovalIn: NSRect(x: point.x - 2, y: point.y - 2, width: 4, height: 4)).fill()
        }
    }
}
#endif
