import AppKit
import CmuxNextDesign

/// `Slider`: a small native slider over `min...max`, snapped to `step` (a hundredth of the range when
/// absent, so a drag sends at most about a hundred `change {value}` events), its track in the scope's
/// primary ink. While a drag runs the app's echoes of earlier values do not move the thumb; the app's
/// value shows when the drag ends. Without `onChange` it only shows the app's value, disabled. The
/// range, step and snap are ``AppSceneSlider``'s.
final class AppSceneSliderNSView: AppSceneNodeNSView {
    private let slider = TrackingSlider()
    /// The last value sent or shown, so a drag sends each snapped value once.
    private var shown: Double = 0
    struct SliderHeightKey: Equatable {
        let controlSize: NSControl.ControlSize
        let scale: CGFloat
    }

    private(set) var cachedSliderHeight: (key: SliderHeightKey, height: CGFloat)?
    private(set) var appliedTrackFillColor: CGColor?

    override init(id: String, node: AppSceneNode) {
        super.init(id: id, node: node)
        slider.controlSize = .small
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(moved)
        slider.onDragEnd = { [weak self] in self?.showAppValue() }
        addSubview(slider)
    }

    private var range: ClosedRange<Double> { AppSceneSlider.range(node) }
    private var step: Double { AppSceneSlider.step(node, range) }

    override func configure(_ node: AppSceneNode) {
        super.configure(node)
        let currentRange = range
        if slider.minValue != currentRange.lowerBound { slider.minValue = currentRange.lowerBound }
        if slider.maxValue != currentRange.upperBound { slider.maxValue = currentRange.upperBound }
        let enabled = node.flag("onChange") && !node.flag("disabled")
        if slider.isEnabled != enabled { slider.isEnabled = enabled }
        if !slider.isDragging { showAppValue() }
    }

    /// Shows the app's value, snapped.
    private func showAppValue() {
        let currentRange = range
        shown = AppSceneSlider.snap(node.number("value") ?? currentRange.lowerBound, currentRange, AppSceneSlider.step(node, currentRange))
        if slider.doubleValue != shown { slider.doubleValue = shown }
    }

    @objc private func moved() {
        guard node.flag("onChange") else { return }
        let currentRange = range
        let snapped = AppSceneSlider.snap(slider.doubleValue, currentRange, AppSceneSlider.step(node, currentRange))
        guard snapped != shown else { return }
        shown = snapped
        send("change", ["value": .number(snapped)])
    }

    private func resolvedSliderHeight() -> CGFloat {
        let key = SliderHeightKey(controlSize: slider.controlSize, scale: window?.backingScaleFactor ?? 2)
        if let cached = cachedSliderHeight, cached.key == key { return cached.height }
        let height = ceil(slider.fittingSize.height)
        cachedSliderHeight = (key, height)
        return height
    }

    override func contentHeight(width: CGFloat) -> CGFloat { resolvedSliderHeight() }

    override func layoutContent(in rect: CGRect) {
        let height = resolvedSliderHeight()
        let nextFrame = CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height).integral
        if slider.frame != nextFrame { slider.frame = nextFrame }
    }

    override func paint() {
        performWithTheme {
            let color = Palette.textPrimary
            let colorCG = color.cgColor
            if appliedTrackFillColor == colorCG, slider.trackFillColor != nil { return }
            slider.trackFillColor = color
            appliedTrackFillColor = colorCG
        }
    }
}

/// An `NSSlider` that says when a drag runs: AppKit's `mouseDown` runs the whole tracking loop.
private final class TrackingSlider: NSSlider {
    private(set) var isDragging = false
    var onDragEnd: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        isDragging = true
        super.mouseDown(with: event)
        isDragging = false
        onDragEnd?()
    }
}
