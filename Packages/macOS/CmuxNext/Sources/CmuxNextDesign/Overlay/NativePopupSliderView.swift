import AppKit

/// A discrete slider keeps its domain labels while changes use the popup's numeric wire value.
@MainActor
final class NativePopupSliderView: NSView {
    let slider = NativePopupDiscreteSlider()
    let currentLabel = ThemedLabel(labelWithString: "")
    private let heading: ThemedLabel
    private let minimumLabel: ThemedLabel
    private let maximumLabel: ThemedLabel
    private let recommendedLabel: ThemedLabel
    /// Its parts span the popup row's padded box (``PopupRowView/contentGuide``): the row layout
    /// of ``NativePopupContent``'s other rows owns the inset, so the slider moves with them.
    private let rowLayout = PopupRowView.Layout()
    struct AppliedStopState: Equatable {
        let index: Int
        let label: String
        let description: String?
        let accessibilityValue: String
    }

    private var descriptor: NativePopupSlider
    private var lastEmittedValue: String?
    private(set) var lastLayoutBounds: NSRect?
    private(set) var appliedStopState: AppliedStopState?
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
            slider.doubleValue = Double(row.value.flatMap(Int.init) ?? selected ?? fallback ?? 0)
            lastEmittedValue = descriptor.selectedValue
        }
        refreshValue()
    }

    private func place(_ view: NSView, _ rect: NSRect) { if view.frame != rect { view.frame = rect } }

    override func layout() {
        super.layout()
        let start = rowLayout.leading
        let width = max(0, bounds.width - rowLayout.leading - rowLayout.trailing)
        let sliderFrame = NSRect(x: start, y: 29, width: width, height: 24)
        if lastLayoutBounds == bounds, slider.frame == sliderFrame { return }
        lastLayoutBounds = bounds
        let half = width / 2
        place(heading, NSRect(x: start, y: 5, width: half, height: 20))
        place(currentLabel, NSRect(x: start + half, y: 5, width: half, height: 20))
        place(slider, sliderFrame)
        place(minimumLabel, NSRect(x: start, y: 56, width: half, height: 18))
        place(maximumLabel, NSRect(x: start + half, y: 56, width: half, height: 18))
        place(recommendedLabel, NSRect(x: start, y: 80, width: width, height: 18))
    }

    @objc private func valueChanged(_ sender: NSSlider) { publishValue() }

    private func refreshValue() {
        let index = min(max(0, Int(slider.doubleValue.rounded())), max(0, descriptor.stops.count - 1))
        if slider.doubleValue != Double(index) { slider.doubleValue = Double(index) }
        guard descriptor.stops.indices.contains(index) else { return }
        let stop = descriptor.stops[index]
        let accessibilityValue = stop.accessibilityLabel ?? stop.label
        let nextState = AppliedStopState(
            index: index,
            label: stop.label,
            description: stop.description,
            accessibilityValue: accessibilityValue
        )
        if appliedStopState == nextState, currentLabel.stringValue == stop.label { return }
        if currentLabel.stringValue != stop.label { currentLabel.stringValue = stop.label }
        if slider.themedToolTip != stop.description { slider.themedToolTip = stop.description }
        slider.setAccessibilityValueDescription(accessibilityValue)
        appliedStopState = nextState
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
            if (event.keyCode == 125 || event.keyCode == 126), navigate(event.keyCode) { return }
            switch event.keyCode {
            case 36, 76: commitValue(true)
            case 53: escape()
            case 123, 125, 124, 126, 115, 119:
                if event.keyCode == 115 { doubleValue = minValue }
                else if event.keyCode == 119 { doubleValue = maxValue }
                else { doubleValue = min(maxValue, max(minValue, doubleValue + ((event.keyCode == 124 || event.keyCode == 126) ? 1 : -1))) }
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
    private var cachedTrackPath: (rect: CGRect, radius: CGFloat, path: CGPath)?
    private var cachedFillPath: (rect: CGRect, radius: CGFloat, path: CGPath)?

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        if let view = controlView { view.performWithTheme { drawTrack(rect) } }
        else { drawTrack(rect) }
    }

    private func drawTrack(_ rect: NSRect) {
        guard rect.width > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let track = CGRect(x: rect.minX, y: rect.midY - 1.5, width: rect.width, height: 3)
        let radius = max(0, min(Metrics.capsuleRadius(track.size), min(track.width, track.height) / 2))
        let trackPath: CGPath
        if let cached = cachedTrackPath, cached.rect == track, cached.radius == radius {
            trackPath = cached.path
        } else {
            let built = CGPath(roundedRect: track, cornerWidth: radius, cornerHeight: radius, transform: nil)
            cachedTrackPath = (track, radius, built)
            trackPath = built
        }
        ctx.setFillColor(Palette.textSecondary.withAlphaComponent(0.2).cgColor)
        ctx.addPath(trackPath)
        ctx.fillPath()
        let fraction = max(0, min(1, CGFloat((doubleValue - minValue) / max(1, maxValue - minValue))))
        let fillWidth = track.width * fraction
        if fillWidth > 0 {
            let fillRect = CGRect(x: track.minX, y: track.minY, width: fillWidth, height: track.height)
            let fillRadius = max(0, min(radius, fillWidth / 2))
            let fillPath: CGPath
            if let cached = cachedFillPath, cached.rect == fillRect, cached.radius == fillRadius {
                fillPath = cached.path
            } else {
                let built = CGPath(roundedRect: fillRect, cornerWidth: fillRadius, cornerHeight: fillRadius, transform: nil)
                cachedFillPath = (fillRect, fillRadius, built)
                fillPath = built
            }
            ctx.setFillColor(Palette.accentFill.withAlphaComponent(isEnabled ? (minimal ? 0.35 : 0.8) : 0.2).cgColor)
            ctx.addPath(fillPath)
            ctx.fillPath()
        }
        guard stopCount > 0 else { return }
        let stopColor = Palette.textSecondary.cgColor
        ctx.setFillColor(stopColor)
        ctx.setStrokeColor(stopColor)
        ctx.setLineWidth(1)
        let denom = CGFloat(max(1, stopCount - 1))
        for index in 0..<stopCount {
            let x = track.minX + track.width * CGFloat(index) / denom
            ctx.fillEllipse(in: CGRect(x: x - 1.5, y: track.midY - 1.5, width: 3, height: 3))
            if index == recommendedIndex {
                ctx.strokeEllipse(in: CGRect(x: x - 3, y: track.midY - 3, width: 6, height: 6))
            }
        }
    }

    override func drawKnob(_ knobRect: NSRect) {
        if let view = controlView { view.performWithTheme { drawThumb(knobRect) } }
        else { drawThumb(knobRect) }
    }

    private func drawThumb(_ knobRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let diameter: CGFloat = minimal ? 8 : 12
        let knob = CGRect(x: knobRect.midX - diameter / 2, y: knobRect.midY - diameter / 2, width: diameter, height: diameter)
        ctx.setFillColor((isEnabled ? Palette.textPrimary : Palette.textTertiary).cgColor)
        ctx.fillEllipse(in: knob)
    }
}
