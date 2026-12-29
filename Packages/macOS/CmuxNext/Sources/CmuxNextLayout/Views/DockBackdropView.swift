import AppKit
import CmuxNextDesign
import QuartzCore

/// The layer under an overlay docked column (dock-column.md, V2): a
/// Liquid Glass rim (`OverlaySurfaceView`, so Reduce Transparency gets the
/// opaque fill) around the column, a subtle shadow on the strip below,
/// and an opaque Ghostty-background fill behind the panes so glass never
/// sits behind terminal text and strip content never shows through a
/// translucent pane. Takes no mouse.
final class DockBackdropView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let fill: ColorKey
        let shadow: ColorKey
        let windowBackground: ColorKey
        let separator: ColorKey
        let isDark: Bool
        let reduceTransparency: Bool
        let scale: CGFloat
    }

    private let shadowView = NSView()
    private let surface = OverlaySurfaceView()
    private let fill = CALayer()
    private let rimMask = CAShapeLayer()
    private var column: CGRect = .zero
    private var lastPlaced: (cover: CGRect, column: CGRect, radius: CGFloat, outerRadius: CGFloat)?
    private var appliedThemeKey: ThemeKey?
    var onPlaceGeometry: (@MainActor () -> Void)?
    var onApplyColors: (@MainActor () -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        shadowView.wantsLayer = true
        addSubview(shadowView)
        addSubview(surface)
        surface.layer?.mask = rimMask
        rimMask.fillRule = .evenOdd
        layer?.addSublayer(fill)
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// `cover` is the backdrop's frame in the superview; `column` the
    /// docked column inside it (superview coordinates).
    func place(cover: CGRect, column: CGRect, paneCornerRadius: CGFloat) {
        let rim = max(0, (cover.width - column.width) / 2)
        // The rim is the dock's padding outside the column: its corner is concentric with the column's.
        let outerRadius = Metrics.corners.nested(in: paneCornerRadius, inset: -rim)
        if let last = lastPlaced, last.cover == cover, last.column == column,
           last.radius == paneCornerRadius, last.outerRadius == outerRadius,
           frame == cover, shadowView.layer?.shadowPath != nil { return }
        lastPlaced = (cover, column, paneCornerRadius, outerRadius)
        if frame != cover { frame = cover }
        let inner = column.offsetBy(dx: -cover.minX, dy: -cover.minY)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if shadowView.frame != bounds { shadowView.frame = bounds }
        if surface.frame != bounds { surface.frame = bounds }
        if surface.cornerRadius != outerRadius { surface.cornerRadius = outerRadius }
        let outer = CGPath(roundedRect: bounds, cornerWidth: outerRadius, cornerHeight: outerRadius, transform: nil)
        let path = CGMutablePath()
        path.addPath(outer)
        path.addPath(CGPath(roundedRect: inner, cornerWidth: paneCornerRadius, cornerHeight: paneCornerRadius, transform: nil))
        if rimMask.frame != bounds { rimMask.frame = bounds }
        rimMask.path = path
        if fill.frame != inner { fill.frame = inner }
        if fill.cornerRadius != paneCornerRadius { fill.cornerRadius = paneCornerRadius }
        if let layer = shadowView.layer {
            layer.shadowPath = outer
            // The raised elevation step (PopupStyle.elevation2), not an opaque halo.
            let shadowOpacity = Float(PopupStyle.elevation2.alpha)
            let shadowRadius = PopupStyle.elevation2.layerRadius
            let shadowOffset = PopupStyle.elevation2.layerOffset()
            if layer.shadowOpacity != shadowOpacity { layer.shadowOpacity = shadowOpacity }
            if layer.shadowRadius != shadowRadius { layer.shadowRadius = shadowRadius }
            if layer.shadowOffset != shadowOffset { layer.shadowOffset = shadowOffset }
        }
        CATransaction.commit()
        self.column = column
        onPlaceGeometry?()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    private func applyColors() {
        let scale = window?.backingScaleFactor ?? 2
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        var changed = false
        performWithTheme {
            // Opaque: the user's docks background laid over it (R55).
            let fillColor = Palette.opaqueFill(for: .docks, base: Palette.windowBackground.withAlphaComponent(1))
            let shadowColor = Palette.shadow
            let key: ThemeKey? = if let fillKey = ColorKey(fillColor, in: effectiveAppearance),
                                    let shadowKey = ColorKey(shadowColor, in: effectiveAppearance),
                                    let bgKey = ColorKey(Palette.windowBackground, in: effectiveAppearance),
                                    let separatorKey = ColorKey(Palette.separator, in: effectiveAppearance) {
                ThemeKey(
                    fill: fillKey,
                    shadow: shadowKey,
                    windowBackground: bgKey,
                    separator: separatorKey,
                    isDark: themeTokens.isDark,
                    reduceTransparency: reduceTransparency,
                    scale: scale
                )
            } else {
                nil
            }
            if let key, appliedThemeKey == key { return }
            effectiveAppearance.performAsCurrentDrawingAppearance {
                fill.backgroundColor = fillColor.cgColor
                shadowView.layer?.shadowColor = shadowColor.cgColor
            }
            appliedThemeKey = key
            changed = true
        }
        guard changed else { return }
        surface.applyTheme()
        onApplyColors?()
    }
}
