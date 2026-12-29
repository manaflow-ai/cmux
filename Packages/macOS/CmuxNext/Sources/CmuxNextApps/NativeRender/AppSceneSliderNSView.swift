import AppKit
import CmuxNextDesign

/// `Slider`: a small native slider over `min...max`, snapped to `step` (a hundredth of the range when
/// absent, so a drag sends at most about a hundred `change {value}` events), its track in the scope's
/// primary ink. While a drag runs the app's echoes of earlier values do not move the thumb; the app's
/// value shows when the drag ends. Without `onChange` it only shows the app's value, disabled. The
/// range, step and snap are ``AppSceneSlider``'s.
final class AppSceneSliderNSView: AppSceneNodeNSView {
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
        let sliderHeight: CGFloat
    }

    private let slider = TrackingSlider()
    /// The last value sent or shown, so a drag sends each snapped value once.
    private var shown: Double = 0
    private var cachedSliderHeight: CGFloat?
    private var appliedLayoutKey: LayoutKey?
    private var appliedTrackFill: ColorKey?
    var layoutApplyCount = 0
    var paintApplyCount = 0
    var measureSliderHeight: @MainActor (NSSlider) -> CGFloat = { ceil($0.fittingSize.height) }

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

    private func resolvedSliderHeight() -> CGFloat {
        if let cachedSliderHeight { return cachedSliderHeight }
        let height = measureSliderHeight(slider)
        cachedSliderHeight = height
        return height
    }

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
        let next = AppSceneSlider.snap(node.number("value") ?? range.lowerBound, range, step)
        shown = next
        if slider.doubleValue != next { slider.doubleValue = next }
    }

    @objc private func moved() {
        guard node.flag("onChange") else { return }
        let snapped = AppSceneSlider.snap(slider.doubleValue, range, step)
        guard snapped != shown else { return }
        shown = snapped
        send("change", ["value": .number(snapped)])
    }

    override func contentHeight(width: CGFloat) -> CGFloat { resolvedSliderHeight() }

    override func layoutContent(in rect: CGRect) {
        let height = resolvedSliderHeight()
        let key = LayoutKey(rect: rect, sliderHeight: height)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1
        let nextFrame = CGRect(x: rect.minX, y: rect.midY - height / 2, width: rect.width, height: height).integral
        if slider.frame != nextFrame { slider.frame = nextFrame }
    }

    override func paint() { // theme-scoped
        let primary = Palette.textPrimary
        let key = ColorKey(primary)
        guard appliedTrackFill != key else { return }
        appliedTrackFill = key
        paintApplyCount += 1
        slider.trackFillColor = primary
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
