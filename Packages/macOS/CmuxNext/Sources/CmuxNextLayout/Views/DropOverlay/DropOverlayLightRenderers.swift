import AppKit
import CmuxNextDesign

/// `edgeGlow`: a soft gradient growing inward from the edge the new pane
/// takes (every edge for a center drop), clipped to the target's shape.
final class EdgeGlowRenderer: DropOverlayRenderer {
    struct UpdateKey: Equatable {
        let target: CGRect
        let zone: DropOverlayZone
        let cornerRadius: CGFloat
        let depth: CGFloat
        let opacity: Float
    }

    struct ClipShapeKey: Equatable {
        let size: CGSize
        let cornerRadius: CGFloat
    }

    struct ColorKey: Equatable {
        let edge: CGColor
        let clear: CGColor
        let labelInk: CGColor
    }

    let style = DropOverlayStyle.edgeGlow
    let view = DropOverlayRenderers.container()
    private let clip = CALayer()
    let clipMask = DropOverlayRenderers.shape()
    private var glows: [CGRectEdge: CAGradientLayer] = [:]
    private let label = DropOverlayLabel()
    private(set) var appliedUpdateKey: UpdateKey?
    private(set) var appliedClipShapeKey: ClipShapeKey?
    private(set) var appliedColorKey: ColorKey?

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

    private static func showsEdge(_ edge: CGRectEdge, for zone: DropOverlayZone) -> Bool {
        switch zone {
        case .left: edge == .minXEdge
        case .right: edge == .maxXEdge
        case .top: edge == .minYEdge
        case .bottom: edge == .maxYEdge
        case .center, .column: true
        }
    }

    func update(_ frame: DropOverlayFrame) {
        let depth = CGFloat(DropOverlayTunables.glowWidth.value)
        let opacity = Float(DropOverlayTunables.glowOpacity.value)
        let key = UpdateKey(target: frame.target, zone: frame.zone, cornerRadius: frame.cornerRadius,
                            depth: depth, opacity: opacity)
        if appliedUpdateKey != key || clipMask.path == nil {
            let local = CGRect(origin: .zero, size: frame.target.size)
            let shapeKey = ClipShapeKey(size: frame.target.size, cornerRadius: frame.cornerRadius)
            Motion.panes.transaction(nil) {
                if clip.frame != frame.target { clip.frame = frame.target }
                if clipMask.frame != local { clipMask.frame = local }
                if appliedClipShapeKey != shapeKey || clipMask.path == nil {
                    clipMask.path = DropOverlayGeometry.roundedRect(local, frame.cornerRadius)
                    appliedClipShapeKey = shapeKey
                }
                for (edge, gradient) in glows {
                    let hidden = !Self.showsEdge(edge, for: frame.zone)
                    if gradient.isHidden != hidden { gradient.isHidden = hidden }
                    let band = DropOverlayGeometry.band(local, edge: edge, depth: depth)
                    if gradient.frame != band { gradient.frame = band }
                    if gradient.opacity != opacity { gradient.opacity = opacity }
                }
            }
            appliedUpdateKey = key
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let color = Palette.tunable(DropOverlayTunables.color.value).withAlphaComponent(1)
            let edgeCG = color.cgColor
            let clearCG = color.withAlphaComponent(0).cgColor
            let labelColor = Palette.textPrimary
            let key = ColorKey(edge: edgeCG, clear: clearCG, labelInk: labelColor.cgColor)
            guard appliedColorKey != key else { return }
            let colors = [edgeCG, clearCG]
            for gradient in glows.values { gradient.colors = colors }
            label.applyTheme(labelColor)
            appliedColorKey = key
        }
    }
}

/// `dimOthers`: a spotlight. Everything in the layout outside the target is
/// dimmed with the theme's shadow color; a hairline traces the lit target.
final class DimOthersRenderer: DropOverlayRenderer {
    struct UpdateKey: Equatable {
        let bounds: CGRect
        let target: CGRect
        let cornerRadius: CGFloat
        let pixel: CGFloat
        let dimAmount: Float
        let dimOutline: Bool
    }

    struct ScrimShapeKey: Equatable {
        let bounds: CGRect
        let target: CGRect
        let cornerRadius: CGFloat
    }

    struct OutlineShapeKey: Equatable {
        let target: CGRect
        let cornerRadius: CGFloat
        let pixel: CGFloat
    }

    struct ColorKey: Equatable {
        let scrim: CGColor
        let outline: CGColor
        let labelInk: CGColor
    }

    let style = DropOverlayStyle.dimOthers
    let view = DropOverlayRenderers.container()
    let scrim = DropOverlayRenderers.shape()
    let outline = DropOverlayRenderers.shape()
    private let label = DropOverlayLabel()
    private(set) var appliedUpdateKey: UpdateKey?
    private(set) var appliedScrimShapeKey: ScrimShapeKey?
    private(set) var appliedOutlineShapeKey: OutlineShapeKey?
    private(set) var appliedColorKey: ColorKey?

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
        if appliedUpdateKey != key || scrim.path == nil || outline.path == nil {
            let scrimKey = ScrimShapeKey(bounds: frame.bounds, target: frame.target, cornerRadius: frame.cornerRadius)
            let outlineKey = OutlineShapeKey(target: frame.target, cornerRadius: frame.cornerRadius, pixel: pixel)
            Motion.panes.transaction(nil) {
                if appliedScrimShapeKey != scrimKey || scrim.path == nil {
                    scrim.path = DropOverlayGeometry.spotlightPath(bounds: frame.bounds, hole: frame.target, cornerRadius: frame.cornerRadius)
                    appliedScrimShapeKey = scrimKey
                }
                if scrim.opacity != dimAmount { scrim.opacity = dimAmount }
                let hideOutline = !dimOutline
                if outline.isHidden != hideOutline { outline.isHidden = hideOutline }
                if outline.lineWidth != pixel { outline.lineWidth = pixel }
                if appliedOutlineShapeKey != outlineKey || outline.path == nil {
                    outline.path = DropOverlayGeometry.roundedRect(frame.target.insetBy(dx: pixel / 2, dy: pixel / 2), frame.cornerRadius)
                    appliedOutlineShapeKey = outlineKey
                }
            }
            appliedUpdateKey = key
        }
        label.place(in: frame.target, frame: frame)
    }

    func applyTheme() {
        view.performWithTheme {
            let scrimCG = Palette.shadow.withAlphaComponent(1).cgColor
            let outlineCG = Palette.tunable(DropOverlayTunables.color.value).withAlphaComponent(0.6).cgColor
            let labelColor = Palette.textPrimary
            let key = ColorKey(scrim: scrimCG, outline: outlineCG, labelInk: labelColor.cgColor)
            guard appliedColorKey != key else { return }
            if scrim.fillColor != scrimCG { scrim.fillColor = scrimCG }
            if outline.strokeColor != outlineCG { outline.strokeColor = outlineCG }
            label.applyTheme(labelColor)
            appliedColorKey = key
        }
    }
}
