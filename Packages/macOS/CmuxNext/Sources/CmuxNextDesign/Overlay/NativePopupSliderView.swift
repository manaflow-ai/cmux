import AppKit

/// A discrete slider keeps its domain labels while changes use the popup's numeric wire value.
@MainActor
final class NativePopupSliderView: NSView {
    private struct LayoutKey: Equatable {
        let bounds: NSRect
        let leading: CGFloat
        let trailing: CGFloat
    }

    private struct StopKey: Equatable {
        let index: Int
        let label: String
        let description: String?
        let accessibilityLabel: String?
    }

    let slider = NativePopupDiscreteSlider()
    let currentLabel = ThemedLabel(labelWithString: "")
    private let heading: ThemedLabel
    private let minimumLabel: ThemedLabel
    private let maximumLabel: ThemedLabel
    private let recommendedLabel: ThemedLabel
    /// Its parts span the popup row's padded box (``PopupRowView/contentGuide``): the row layout
    /// of ``NativePopupContent``'s other rows owns the inset, so the slider moves with them.
    private let rowLayout = PopupRowView.Layout()
    private var descriptor: NativePopupSlider
    private var lastEmittedValue: String?
    private var appliedLayoutKey: LayoutKey?
    private var appliedStopKey: StopKey?
    var layoutApplyCount = 0
    var stopRefreshApplyCount = 0
    var change: (String) -> Void = { _ in }
    var commit: () -> Void = {}
    var prepareCommit: (() -> (() -> Void)?)?
    var escape: () -> Void = {}
    var preferredHeight: CGFloat { Self.preferredHeight(for: descriptor) }
    /// The row's height for `descriptor`, known before its view exists (the popup's row window).
    static func preferredHeight(for descriptor: NativePopupSlider) -> CGFloat { descriptor.recommendedLabel == nil ? 84 : 104 }
    override var isFlipped: Bool { true }

    init(row: NativePopupRow, descriptor: NativePopupSlider) {
        self.descriptor = descriptor
        heading = ThemedLabel(labelWithString: row.label)
        minimumLabel = ThemedLabel(labelWithString: descriptor.minimumLabel ?? "")
        maximumLabel = ThemedLabel(labelWithString: descriptor.maximumLabel ?? "")
        recommendedLabel = ThemedLabel(labelWithString: descriptor.recommendedLabel ?? "")
        lastEmittedValue = descriptor.selectedValue
        super.init(frame: .zero)
        for label in [heading, currentLabel, minimumLabel, maximumLabel, recommendedLabel] {
            label.font = Typography.caption
            label.ink = row.disabled == true ? .tertiary : .secondary
            label.lineBreakMode = .byTruncatingTail
            addSubview(label)
        }
        heading.font = Typography.body
        currentLabel.alignment = .right
        maximumLabel.alignment = .right
        recommendedLabel.alignment = .center
        let cell = NativePopupDiscreteSliderCell()
        cell.minimal = descriptor.style == .minimal
        cell.stopCount = descriptor.stops.count
        cell.recommendedIndex = descriptor.stops.firstIndex { $0.value == descriptor.recommendedValue }
        slider.cell = cell
        slider.minValue = 0
        slider.maxValue = Double(max(1, descriptor.stops.count - 1))
        let selected = descriptor.stops.firstIndex { $0.value == descriptor.selectedValue }
        let fallback = descriptor.stops.firstIndex { $0.value == descriptor.defaultValue }
        let position = row.value.flatMap(Int.init).flatMap { descriptor.stops.indices.contains($0) ? $0 : nil }
        slider.doubleValue = Double(position ?? selected ?? fallback ?? 0)
        slider.isContinuous = true
        slider.isEnabled = row.disabled != true && !descriptor.stops.isEmpty
        slider.setAccessibilityLabel(descriptor.accessibilityLabel ?? row.label)
        slider.target = self
        slider.action = #selector(valueChanged(_:))
        slider.commitValue = { [weak self] close in
            guard let self, slider.isEnabled else { return }
            let finish: (() -> Void)?
            if !close { finish = nil }
            else if let prepareCommit { finish = prepareCommit() }
            else { finish = commit }
            publishValue()
            finish?()
        }
        slider.escape = { [weak self] in self?.escape() }
        addSubview(slider)
        setAccessibilityIdentifier(row.id)
        refreshValue()
    }

    required init?(coder: NSCoder) { nil }

    func update(row: NativePopupRow) {
        guard let descriptor = row.slider else { return }
        self.descriptor = descriptor
        if !slider.isInteracting {
            let selected = descriptor.stops.firstIndex { $0.value == descriptor.selectedValue }
            let fallback = descriptor.stops.firstIndex { $0.value == descriptor.defaultValue }
            let nextValue = Double(row.value.flatMap(Int.init) ?? selected ?? fallback ?? 0)
            if slider.doubleValue != nextValue { slider.doubleValue = nextValue }
            lastEmittedValue = descriptor.selectedValue
        }
        refreshValue()
    }

    override func layout() {
        super.layout()
        let start = rowLayout.leading
        let trailing = rowLayout.trailing
        let key = LayoutKey(bounds: bounds, leading: start, trailing: trailing)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        let width = max(0, bounds.width - start - trailing)
        let headingFrame = NSRect(x: start, y: 5, width: width / 2, height: 20)
        if heading.frame != headingFrame { heading.frame = headingFrame }
        let currentFrame = NSRect(x: start + width / 2, y: 5, width: width / 2, height: 20)
        if currentLabel.frame != currentFrame { currentLabel.frame = currentFrame }
        let sliderFrame = NSRect(x: start, y: 29, width: width, height: 24)
        if slider.frame != sliderFrame { slider.frame = sliderFrame }
        let minFrame = NSRect(x: start, y: 56, width: width / 2, height: 18)
        if minimumLabel.frame != minFrame { minimumLabel.frame = minFrame }
        let maxFrame = NSRect(x: start + width / 2, y: 56, width: width / 2, height: 18)
        if maximumLabel.frame != maxFrame { maximumLabel.frame = maxFrame }
        let recFrame = NSRect(x: start, y: 80, width: width, height: 18)
        if recommendedLabel.frame != recFrame { recommendedLabel.frame = recFrame }
    }

    @objc private func valueChanged(_ sender: NSSlider) { publishValue() }

    private func refreshValue() {
        let index = min(max(0, Int(slider.doubleValue.rounded())), max(0, descriptor.stops.count - 1))
        let snapped = Double(index)
        if slider.doubleValue != snapped { slider.doubleValue = snapped }
        guard descriptor.stops.indices.contains(index) else { return }
        let stop = descriptor.stops[index]
        let key = StopKey(index: index, label: stop.label, description: stop.description, accessibilityLabel: stop.accessibilityLabel)
        guard appliedStopKey != key else { return }
        appliedStopKey = key
        stopRefreshApplyCount += 1
        if currentLabel.stringValue != stop.label { currentLabel.stringValue = stop.label }
        slider.themedToolTip = stop.description
        slider.setAccessibilityValueDescription(stop.accessibilityLabel ?? stop.label)
    }

    private func publishValue() {
        refreshValue()
        let index = Int(slider.doubleValue)
        guard descriptor.stops.indices.contains(index) else { return }
        let value = descriptor.stops[index].value
        guard value != lastEmittedValue else { return }
        lastEmittedValue = value
        change(String(index))
    }
}

@MainActor
class NativePopupTrackingSlider: NSSlider {
    private var interactionDepth = 0
    /// AppKit is tracking this slider (a drag or a key): the popup must not replace it.
    var isInteracting: Bool { interactionDepth > 0 }
    /// The outermost interaction ended: a popup update deferred during the drag applies now.
    var interactionEnded: (() -> Void)?

    /// Runs `body` as one interaction; nested calls (a subclass around `super`) end once.
    func interact(_ body: () -> Void) {
        interactionDepth += 1
        body()
        interactionDepth -= 1
        if interactionDepth == 0 { interactionEnded?() }
    }

    override func mouseDown(with event: NSEvent) {
        interact { super.mouseDown(with: event) }
    }

    override func keyDown(with event: NSEvent) {
        interact { super.keyDown(with: event) }
    }
}

@MainActor
final class NativePopupDiscreteSlider: NativePopupTrackingSlider {
    var commitValue: (Bool) -> Void = { _ in }
    var navigate: (UInt16) -> Bool = { _ in false }
    var escape: () -> Void = {}

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        // The release's commit is part of the drag: a deferred popup update waits for it.
        interact {
            super.mouseDown(with: event)
            commitValue(false)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled else { return }
        interact {
            if [125, 126].contains(event.keyCode), navigate(event.keyCode) { return }
            switch event.keyCode {
            case 36, 76: commitValue(true)
            case 53: escape()
            case 123, 125, 124, 126, 115, 119:
                if event.keyCode == 115 { doubleValue = minValue }
                else if event.keyCode == 119 { doubleValue = maxValue }
                else { doubleValue = min(maxValue, max(minValue, doubleValue + ([124, 126].contains(event.keyCode) ? 1 : -1))) }
                _ = sendAction(action, to: target)
            default: super.keyDown(with: event)
            }
        }
    }
}

@MainActor
private final class NativePopupDiscreteSliderCell: NSSliderCell {
    var minimal = false
    var stopCount = 0
    var recommendedIndex: Int?

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        if let view = controlView { view.performWithTheme { drawTrack(rect) } }
        else { drawTrack(rect) }
    }

    private func drawTrack(_ rect: NSRect) {
        let track = NSRect(x: rect.minX, y: rect.midY - 1.5, width: rect.width, height: 3)
        let radius = Metrics.capsuleRadius(track.size)
        let secondary = Palette.textSecondary
        secondary.withAlphaComponent(0.2).setFill()
        NSBezierPath(roundedRect: track, xRadius: radius, yRadius: radius).fill()
        let fraction = CGFloat((doubleValue - minValue) / max(1, maxValue - minValue))
        Palette.accentFill.withAlphaComponent(isEnabled ? (minimal ? 0.35 : 0.8) : 0.2).setFill()
        NSBezierPath(roundedRect: NSRect(x: track.minX, y: track.minY, width: track.width * fraction, height: track.height), xRadius: radius, yRadius: radius).fill()
        if stopCount > 0 {
            secondary.setFill()
            let denom = CGFloat(max(1, stopCount - 1))
            for index in 0..<stopCount {
                let x = track.minX + track.width * CGFloat(index) / denom
                NSBezierPath(ovalIn: NSRect(x: x - 1.5, y: track.midY - 1.5, width: 3, height: 3)).fill()
            }
            if let rec = recommendedIndex, rec >= 0, rec < stopCount {
                let x = track.minX + track.width * CGFloat(rec) / denom
                secondary.setStroke()
                NSBezierPath(ovalIn: NSRect(x: x - 3, y: track.midY - 3, width: 6, height: 6)).stroke()
            }
        }
    }

    override func drawKnob(_ knobRect: NSRect) {
        if let view = controlView { view.performWithTheme { drawThumb(knobRect) } }
        else { drawThumb(knobRect) }
    }

    private func drawThumb(_ knobRect: NSRect) {
        let diameter: CGFloat = minimal ? 8 : 12
        let knob = NSRect(x: knobRect.midX - diameter / 2, y: knobRect.midY - diameter / 2, width: diameter, height: diameter)
        (isEnabled ? Palette.textPrimary : Palette.textTertiary).setFill()
        NSBezierPath(ovalIn: knob).fill()
    }
}
