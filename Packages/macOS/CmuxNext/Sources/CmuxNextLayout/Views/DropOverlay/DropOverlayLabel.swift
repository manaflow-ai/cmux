import AppKit
import CmuxNextDesign

/// The drop label ("Split Right"): one line, centered in a rect, hidden
/// when the rect is narrower than the tunable minimum or labels are off.
@MainActor
final class DropOverlayLabel {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct NaturalSizeKey: Equatable {
        let text: String
        let font: NSFont
    }

    private struct PlacementKey: Equatable {
        let rect: CGRect
        let label: String
        let font: NSFont
        let space3: CGFloat
    }

    let field = ChromeLabel(labelWithString: "")
    private var cachedNaturalSize: (key: NaturalSizeKey, size: CGSize)?
    private var lastPlacementKey: PlacementKey?
    private var appliedColorKey: ColorKey?
    var onMeasureNaturalSize: (@MainActor () -> Void)?
    var onPlaceFrame: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

    init() {
        field.alignment = .center
        field.lineBreakMode = .byTruncatingTail
        field.font = Typography.bodyEmphasized
        field.translatesAutoresizingMaskIntoConstraints = true
    }

    /// Centers the label in `rect` (the label's superview coordinates).
    func place(in rect: CGRect, frame: DropOverlayFrame) {
        let minimum = CGFloat(DropOverlayTunables.labelMinWidth.value)
        // The final size decides, so the label does not flicker while the overlay grows.
        let scale = frame.target.width > 0 ? frame.finalTarget.width / frame.target.width : 1
        let hidden = !frame.showsLabel || frame.label.isEmpty || rect.width * scale < minimum || rect.height < Metrics.space6
        if field.isHidden != hidden { field.isHidden = hidden }
        guard !hidden else {
            lastPlacementKey = nil
            return
        }
        let font = Typography.bodyEmphasized
        let space3 = Metrics.space3
        let placementKey = PlacementKey(rect: rect, label: frame.label, font: font, space3: space3)
        guard lastPlacementKey != placementKey else { return }
        lastPlacementKey = placementKey
        if field.font != font { field.font = font }
        if field.stringValue != frame.label { field.stringValue = frame.label }
        // The natural text size (a truncating label reports no intrinsic width).
        let sizeKey = NaturalSizeKey(text: frame.label, font: font)
        let size: CGSize
        if let cached = cachedNaturalSize, cached.key == sizeKey {
            size = cached.size
        } else {
            let measured = field.naturalSize
            cachedNaturalSize = (sizeKey, measured)
            onMeasureNaturalSize?()
            size = measured
        }
        let width = min(size.width, max(rect.width - space3 * 2, 0))
        let nextFrame = CGRect(x: rect.midX - width / 2, y: rect.midY - size.height / 2, width: width, height: size.height).integral
        if field.frame != nextFrame { field.frame = nextFrame }
        onPlaceFrame?()
    }

    func applyTheme(_ color: NSColor) {
        let key = ColorKey(color)
        guard appliedColorKey != key else { return }
        appliedColorKey = key
        field.textColor = color
        onApplyTheme?()
    }
}

/// A plain flipped view that never takes hits.
final class PassthroughView: NSView {
    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
