import AppKit
import CmuxNextDesign
import QuartzCore

/// The group underline plus a faint wash behind member tabs, from the chip's
/// pill to the last member's trailing edge. Drawn behind the tab layers.
final class TabGroupBandCell {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct AppliedGeometryKey: Equatable {
        let span: CGRect
        let lineWidth: CGFloat
        let lineHeight: CGFloat
        let cornerRadius: CGFloat
        let opacity: Float
    }

    private struct AppliedColorKey: Equatable {
        let wash: ColorKey
        let line: ColorKey
    }

    let washLayer = CALayer()
    let lineLayer = CALayer()
    var color: GroupTint { didSet { if oldValue != color { updateColors() } } }
    var themeScope: ThemeScope = .app { didSet { updateColors() } }
    /// The dragged tab set the band's end at the last frame write (`TabStripView.applyGroupFrames`).
    var endFollowsDrag = false
    private var lastGeometryKey: AppliedGeometryKey?
    private var appliedColorKey: AppliedColorKey?
    var onApplyGeometry: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?

    init(color: GroupTint) {
        self.color = color
        let none: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull(), "opacity": NSNull(), "backgroundColor": NSNull()]
        washLayer.actions = none
        lineLayer.actions = none
        washLayer.cornerCurve = .continuous
        lineLayer.cornerCurve = .continuous
        // Anchored at the leading edge: a move of the start alone keeps the end (`pinsEnd`).
        washLayer.anchorPoint = .zero
        lineLayer.anchorPoint = .zero
        washLayer.zPosition = -1
        // Above lifted (dragged) tabs so a dragged group keeps its underline.
        lineLayer.zPosition = 12
        updateColors()
    }

    func addTo(_ parent: CALayer) {
        parent.addSublayer(washLayer)
        parent.addSublayer(lineLayer)
    }

    func remove() {
        washLayer.removeFromSuperlayer()
        lineLayer.removeFromSuperlayer()
    }

    /// `span` covers the group from its chip to its last member, in the
    /// clip layer's coordinates. Collapsed groups pass a zero-width line.
    func apply(span: CGRect, lineWidth: CGFloat, lineHeight: CGFloat, cornerRadius: CGFloat, opacity: Float) {
        let key = AppliedGeometryKey(span: span, lineWidth: lineWidth, lineHeight: lineHeight, cornerRadius: cornerRadius, opacity: opacity)
        guard lastGeometryKey != key else { return }
        lastGeometryKey = key
        washLayer.frame = span
        washLayer.cornerRadius = cornerRadius
        washLayer.opacity = opacity
        lineLayer.frame = CGRect(x: span.minX, y: span.maxY - lineHeight, width: max(0, lineWidth), height: lineHeight)
        lineLayer.cornerRadius = lineHeight / 2
        lineLayer.opacity = lineWidth > 0.5 ? opacity : 0
        onApplyGeometry?()
    }

    func updateColors() {
        themeScope.perform {
            // The group's swatch and its wash, or the custom color, as the sidebar's groups draw it (GroupTint.headerFill).
            // No color: the theme's faint neutral step, no hue, so the members still read as one group (Leo 2026-11-05:
            // "a grouped up thing"); `.clear` with an alpha would be a faint black.
            let headerFill = color.headerFill
            let wash = color.isNone ? Palette.sidebarStep : headerFill.withAlphaComponent(0.09)
            let key = AppliedColorKey(wash: ColorKey(wash), line: ColorKey(headerFill))
            guard appliedColorKey != key else { return }
            appliedColorKey = key
            washLayer.backgroundColor = wash.cgColor
            lineLayer.backgroundColor = headerFill.cgColor
            onApplyColors?()
        }
    }
}
