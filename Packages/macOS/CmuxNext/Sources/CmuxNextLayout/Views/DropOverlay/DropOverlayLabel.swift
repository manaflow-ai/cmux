import AppKit
import CmuxNextDesign

/// The drop label ("Split Right"): one line, centered in a rect, hidden
/// when the rect is narrower than the tunable minimum or labels are off.
@MainActor
final class DropOverlayLabel {
    struct MetricsKey: Equatable {
        let text: String
        let font: NSFont
        let scale: CGFloat
    }

    struct PlaceKey: Equatable {
        let rect: CGRect
        let label: String
        let showsLabel: Bool
        let targetWidth: CGFloat
        let finalTargetWidth: CGFloat
        let minWidth: CGFloat
        let space3: CGFloat
        let space6: CGFloat
        let font: NSFont
        let scale: CGFloat
    }

    let field = ChromeLabel(labelWithString: "")
    private(set) var cachedMetrics: (key: MetricsKey, size: CGSize)?
    private(set) var appliedPlaceKey: PlaceKey?
    private(set) var appliedTextColor: CGColor?

    init() {
        field.alignment = .center
        field.lineBreakMode = .byTruncatingTail
        field.font = Typography.bodyEmphasized
        field.translatesAutoresizingMaskIntoConstraints = true
    }

    /// Centers the label in `rect` (the label's superview coordinates).
    func place(in rect: CGRect, frame: DropOverlayFrame) {
        let minimum = CGFloat(DropOverlayTunables.labelMinWidth.value)
        let font = Typography.bodyEmphasized
        let space3 = Metrics.space3
        let space6 = Metrics.space6
        let backingScale = field.window?.backingScaleFactor ?? 2
        // The final size decides, so the label does not flicker while the overlay grows.
        let scale = frame.target.width > 0 ? frame.finalTarget.width / frame.target.width : 1
        let hidden = !frame.showsLabel || frame.label.isEmpty || rect.width * scale < minimum || rect.height < space6
        let key = PlaceKey(rect: rect, label: frame.label, showsLabel: frame.showsLabel,
                           targetWidth: frame.target.width, finalTargetWidth: frame.finalTarget.width,
                           minWidth: minimum, space3: space3, space6: space6, font: font, scale: backingScale)
        if hidden {
            if field.isHidden != true { field.isHidden = true }
            appliedPlaceKey = key
            return
        }
        if field.isHidden { field.isHidden = false }
        if field.font != font { field.font = font }
        if field.stringValue != frame.label { field.stringValue = frame.label }
        // The natural text size (a truncating label reports no intrinsic width).
        let metricsKey = MetricsKey(text: frame.label, font: font, scale: backingScale)
        let size: CGSize
        if let cached = cachedMetrics, cached.key == metricsKey {
            size = cached.size
        } else {
            let measured = field.naturalSize
            cachedMetrics = (metricsKey, measured)
            size = measured
        }
        let width = min(size.width, max(rect.width - space3 * 2, 0))
        let targetFrame = CGRect(x: rect.midX - width / 2, y: rect.midY - size.height / 2, width: width, height: size.height).integral
        if appliedPlaceKey == key, field.frame == targetFrame { return }
        if field.frame != targetFrame { field.frame = targetFrame }
        appliedPlaceKey = key
    }

    func applyTheme(_ color: NSColor) {
        let resolved = color.cgColor
        guard appliedTextColor != resolved || field.textColor != color else { return }
        field.textColor = color
        appliedTextColor = resolved
    }
}

/// A plain flipped view that never takes hits.
final class PassthroughView: NSView {
    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
