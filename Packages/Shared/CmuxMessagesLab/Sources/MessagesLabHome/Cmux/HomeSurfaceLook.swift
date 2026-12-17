import AppKit

/// cmux (Aziz 2026-12-16, a design prototype): how the Chief page draws the surfaces that are glass
/// today, the name pill and the message box here (the host restyles the list panel, its buttons and
/// the agent pill card itself). Every look but ``glass`` draws no glass, no blur and no
/// translucency: each is an opaque plate painted from the pane's own background, on its own axis.
public enum HomeSurfaceLook: String, Sendable, CaseIterable {
    /// Today's Liquid Glass.
    case glass
    /// Tone, not translucency: an opaque step of the background; no line, no shadow.
    case solid
    /// Line, not fill: the background itself, drawn with a one-pixel hairline.
    case outline
    /// No chrome: no fill, no line, no shadow; the glyphs and the text sit on the chat.
    case flat
    /// Depth, not blur: an opaque card lifted on a soft shadow.
    case elevated

    /// The header band this look draws over the chat (glass keeps the host's own choice).
    public var headerBand: HomeTopFadeStyle? {
        switch self {
        case .glass: nil
        case .solid: .solidBand
        case .outline: .hairlineBand
        case .flat: .backgroundTint
        case .elevated: .edgeShadow
        }
    }
}

/// The paint of one plate: fill, edge and shadow (nil fill: clear).
struct HomeSurfacePaint: Equatable {
    var fill: NSColor?
    var edge: NSColor?
    var edgeWidth: CGFloat = 0
    var shadowOpacity: Float = 0
    var shadowRadius: CGFloat = 0
    var shadowOffsetY: CGFloat = 0
}

/// Which plate: a wide field (the message box), a capsule label (the name pill) or a round button.
enum HomeSurfaceRole { case field, pill, button }

extension HomeSurfaceLook {
    /// `background` moved `amount` toward black (light) or white (dark), opaque: one tone step.
    static func step(_ background: NSColor, light: Bool, _ amount: CGFloat) -> NSColor {
        let base = (background.usingColorSpace(.sRGB) ?? background).withAlphaComponent(1)
        return base.blended(withFraction: amount, of: light ? .black : .white) ?? base
    }

    /// The plate for `role` on `background` (the pane's, opaque or not), in a light or dark theme.
    func paint(_ role: HomeSurfaceRole, background: NSColor, light: Bool) -> HomeSurfacePaint {
        switch self {
        case .glass, .flat:
            return HomeSurfacePaint()
        case .solid:
            let amount: CGFloat = switch role {
            case .field: light ? 0.05 : 0.09
            case .pill: light ? 0.06 : 0.11
            case .button: light ? 0.08 : 0.14
            }
            return HomeSurfacePaint(fill: Self.step(background, light: light, amount))
        case .outline:
            return HomeSurfacePaint(fill: Self.step(background, light: light, 0), edge: Self.step(background, light: light, light ? 0.18 : 0.24), edgeWidth: 1)
        case .elevated:
            let card = light ? NSColor.white : Self.step(background, light: light, 0.12)
            return HomeSurfacePaint(fill: card, edge: Self.step(background, light: light, light ? 0.08 : 0.16), edgeWidth: light ? 0.5 : 0,
                                    shadowOpacity: light ? 0.14 : 0.5, shadowRadius: role == .button ? 4 : 10,
                                    shadowOffsetY: role == .button ? 1 : 3)
        }
    }
}

/// An opaque plate a non-glass look draws where the glass was. Takes no clicks of its own; its
/// subviews (a moved button) take theirs.
final class HomeSurfacePlateView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        layer?.actions = ["bounds": NSNull(), "position": NSNull(), "backgroundColor": NSNull(), "borderColor": NSNull(),
                          "shadowOpacity": NSNull(), "shadowPath": NSNull(), "cornerRadius": NSNull()]
    }
    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }

    func apply(_ paint: HomeSurfacePaint, radius: CGFloat) {
        guard let layer else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.cornerRadius = radius
        layer.backgroundColor = paint.fill?.cgColor
        layer.borderWidth = paint.edgeWidth
        layer.borderColor = paint.edge?.cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = paint.shadowOpacity
        layer.shadowRadius = paint.shadowRadius
        layer.shadowOffset = CGSize(width: 0, height: -paint.shadowOffsetY)
        layer.shadowPath = paint.shadowOpacity > 0 ? CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil) : nil
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        guard let layer, layer.shadowOpacity > 0 else { return }
        let r = layer.cornerRadius
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: r, cornerHeight: r, transform: nil)
    }
}

extension HomeSurfacePaint {
    /// Paints a plain layer (a view's backing layer) with this plate; a shadow follows its bounds.
    func apply(to layer: CALayer?, radius: CGFloat) {
        guard let layer else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        layer.masksToBounds = false
        layer.cornerRadius = radius
        layer.backgroundColor = fill?.cgColor
        layer.borderWidth = edgeWidth
        layer.borderColor = edge?.cgColor
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = shadowOpacity
        layer.shadowRadius = shadowRadius
        layer.shadowOffset = CGSize(width: 0, height: -shadowOffsetY)
        CATransaction.commit()
    }
}
