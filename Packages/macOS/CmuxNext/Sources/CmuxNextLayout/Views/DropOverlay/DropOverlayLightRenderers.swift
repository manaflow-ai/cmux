import AppKit
import CmuxNextDesign

/// `edgeGlow`: a soft gradient growing inward from the edge the new pane
/// takes (every edge for a center drop), clipped to the target's shape.
final class EdgeGlowRenderer: DropOverlayRenderer {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct UpdateKey: Equatable {
        let target: CGRect
        let zone: DropOverlayZone
        let cornerRadius: CGFloat
        let depth: CGFloat
        let opacity: Float
    }

    private struct ThemeKey: Equatable {
        let glow: ColorKey
        let text: ColorKey
    }

    let style = DropOverlayStyle.edgeGlow
    let view = DropOverlayRenderers.container()
    private let clip = CALayer()
    private let clipMask = DropOverlayRenderers.shape()
    private var glows: [CGRectEdge: CAGradientLayer] = [:]
    private let label = DropOverlayLabel()
    private var lastUpdateKey: UpdateKey?
    private var appliedThemeKey: ThemeKey?
    var onUpdateGeometry: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

    init() {
        clip.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        clipMask.fillColor = NSColor.black.cgColor
        clip.mask = clipMask
        for edge in [CGRectEdge.minXEdge, .maxXEdge, .minYEdge, .maxYEdge] {
            let gradient = CAGradientLayer()
            gradient.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "colors": NSNull(), "opacity": NSNull()]
            // Gradient start at the edge, end inward (layer space is flipped like the plane).
            switch edge {
            case .minXEdge: (gradient.startPoint, gradient.endPoint) = (CGPoint(x: 0, y: 0.5), CGPoint(x: 1, y: 0.5))
            case .maxXEdge: (gradient.startPoint, gradient.endPoint) = (CGPoint(x: 1, y: 0.5), CGPoint(x: 0, y: 0.5))
            case .minYEdge: (gradient.startPoint, gradient.endPoint) = (CGPoint(x: 0.5, y: 0), CGPoint(x: 0.5, y: 1))
            case .maxYEdge: (gradient.startPoint, gradient.endPoint) = (CGPoint(x: 0.5, y: 1), CGPoint(x: 0.5, y: 0))
            }
            clip.addSublayer(gradient)
            glows[edge] = gradient
        }
        view.layer?.addSublayer(clip)
        view.addSubview(label.field)
    }

    func update(_ frame: DropOverlayFrame) {
        let depth = CGFloat(DropOverlayTunables.glowWidth.value)
        let opacity = Float(DropOverlayTunables.glowOpacity.value)
        let key = UpdateKey(target: frame.target, zone: frame.zone, cornerRadius: frame.cornerRadius, depth: depth, opacity: opacity)
        if lastUpdateKey != key {
            lastUpdateKey = key
            let edges = Set(DropOverlayGeometry.glowEdges(frame.zone))
            let local = CGRect(origin: .zero, size: frame.target.size)
            Motion.panes.transaction(nil) {
                clip.frame = frame.target
                clipMask.frame = local
                clipMask.path = DropOverlayGeometry.roundedRect(local, frame.cornerRadius)
                for (edge, gradient) in glows {
                    gradient.isHidden = !edges.contains(edge)
                    gradient.frame = DropOverlayGeometry.band(local, edge: edge, depth: depth)
                    gradient.opacity = opacity
                }
            }
            onUpdateGeometry?()
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let color = Palette.tunable(DropOverlayTunables.color.value).withAlphaComponent(1)
            let textPrimary = Palette.textPrimary
            let key = ThemeKey(glow: ColorKey(color), text: ColorKey(textPrimary))
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            let colors = [color.cgColor, color.withAlphaComponent(0).cgColor]
            for gradient in glows.values { gradient.colors = colors }
            label.applyTheme(textPrimary)
            onApplyTheme?()
        }
    }
}

/// `dimOthers`: a spotlight. Everything in the layout outside the target is
/// dimmed with the theme's shadow color; a hairline traces the lit target.
final class DimOthersRenderer: DropOverlayRenderer {
    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct UpdateKey: Equatable {
        let bounds: CGRect
        let target: CGRect
        let cornerRadius: CGFloat
        let pixel: CGFloat
        let dimAmount: Float
        let dimOutline: Bool
    }

    private struct ThemeKey: Equatable {
        let shadow: ColorKey
        let outline: ColorKey
        let text: ColorKey
    }

    let style = DropOverlayStyle.dimOthers
    let view = DropOverlayRenderers.container()
    private let scrim = DropOverlayRenderers.shape()
    private let outline = DropOverlayRenderers.shape()
    private let label = DropOverlayLabel()
    private var lastUpdateKey: UpdateKey?
    private var appliedThemeKey: ThemeKey?
    var onUpdateGeometry: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

    init() {
        scrim.fillRule = .evenOdd
        outline.fillColor = nil
        view.layer?.addSublayer(scrim)
        view.layer?.addSublayer(outline)
        view.addSubview(label.field)
    }

    func update(_ frame: DropOverlayFrame) {
        let pixel = 1 / max(view.window?.backingScaleFactor ?? 2, 1)
        let dimAmount = Float(DropOverlayTunables.dimAmount.value)
        let dimOutline = DropOverlayTunables.dimOutline.value
        let key = UpdateKey(bounds: frame.bounds, target: frame.target, cornerRadius: frame.cornerRadius,
                            pixel: pixel, dimAmount: dimAmount, dimOutline: dimOutline)
        if lastUpdateKey != key {
            lastUpdateKey = key
            Motion.panes.transaction(nil) {
                scrim.path = DropOverlayGeometry.spotlightPath(bounds: frame.bounds, hole: frame.target, cornerRadius: frame.cornerRadius)
                scrim.opacity = dimAmount
                outline.isHidden = !dimOutline
                outline.lineWidth = pixel
                outline.path = DropOverlayGeometry.roundedRect(frame.target.insetBy(dx: pixel / 2, dy: pixel / 2), frame.cornerRadius)
            }
            onUpdateGeometry?()
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let shadow = Palette.shadow.withAlphaComponent(1)
            let outlineColor = Palette.tunable(DropOverlayTunables.color.value).withAlphaComponent(0.6)
            let textPrimary = Palette.textPrimary
            let key = ThemeKey(shadow: ColorKey(shadow), outline: ColorKey(outlineColor), text: ColorKey(textPrimary))
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            scrim.fillColor = shadow.cgColor
            outline.strokeColor = outlineColor.cgColor
            label.applyTheme(textPrimary)
            onApplyTheme?()
        }
    }
}
