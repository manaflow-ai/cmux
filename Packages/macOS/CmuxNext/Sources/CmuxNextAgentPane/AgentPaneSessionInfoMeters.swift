import AppKit
import CmuxNextDesign

// Session Info's small painted views: the run marks, the segmented meter and the thin meter. Moved out of
// AgentPaneSessionInfoContent.swift so that file stays under its godfile budget.

final class SessionInfoMarksView: NSView {
    private let tones: [AgentPaneSessionInfoModel.Tone]
    private let colors: AgentPaneSessionInfoColors
    var count: Int { tones.count }

    init(tones: [AgentPaneSessionInfoModel.Tone], colors: AgentPaneSessionInfoColors) {
        self.tones = tones
        self.colors = colors
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        for (index, tone) in tones.enumerated() {
            let rect = CGRect(x: CGFloat(index) * 8 + 1, y: 1, width: 4, height: 4)
            let path = NSBezierPath(ovalIn: rect)
            switch tone {
            case .failed: colors.danger.setFill()
            case .running, .accent: colors.accent.setFill()
            case .done: colors.secondary.setFill()
            case .waiting, .muted: colors.tertiary.setStroke(); path.lineWidth = 1
            }
            if tone == .waiting || tone == .muted { path.stroke() } else { path.fill() }
        }
    }
}

/// A segmented meter used by Context and Usage. The page supplies shares and color tokens;
/// the App only paints the stacked bar.
final class SessionInfoSegmentsView: NSView {
    private let values: [AgentPaneSessionInfoModel.Segment]
    private let colors: AgentPaneSessionInfoColors

    init(values: [AgentPaneSessionInfoModel.Segment], colors: AgentPaneSessionInfoColors) {
        self.values = values
        self.colors = colors
        super.init(frame: .zero)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        var x = bounds.minX
        let total = values.reduce(0) { $0 + max(0, $1.share) }
        guard total > 0 else { return }
        for value in values {
            let width = bounds.width * CGFloat(max(0, value.share) / total)
            colors.color(for: value.color).setFill()
            NSBezierPath(roundedRect: CGRect(x: x, y: bounds.minY, width: width, height: bounds.height), xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill() // radius-allow: a capsule meter segment, not a button
            x += width
        }
    }
}

/// A thin meter: a track in the hover fill and the value in the secondary ink.
final class SessionInfoMeterView: NSView {
    private let fill = CALayer()
    private let value: Double

    init(value: Double, colors: AgentPaneSessionInfoColors) {
        self.value = min(1, max(0, value))
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = colors.hover.cgColor
        fill.backgroundColor = colors.secondary.cgColor
        layer?.addSublayer(fill)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2 // radius-allow: a capsule meter track, not a button
        fill.cornerRadius = bounds.height / 2 // radius-allow: the meter's capsule fill
        // motion: allow the fill's frame is set, never animated (layout, not an animation)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.frame = CGRect(x: 0, y: 0, width: bounds.width * value, height: bounds.height)
        CATransaction.commit()
    }
}
