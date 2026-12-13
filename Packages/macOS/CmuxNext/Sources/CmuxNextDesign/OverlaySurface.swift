public import AppKit
import CmuxTheme

/// An overlay surface drawn in an `OverlayMaterial`, with one shape (a
/// continuous rounded rect of `cornerRadius`) whatever the material, so the
/// overlay's frame, corners and motion are the same on every path. It
/// follows Reduce Transparency live (`ReduceTransparency`) and re-reads
/// theme colors whenever its effective appearance or theme scope changes.
/// Content goes in `contentView`, above the material, and may size the
/// surface through constraints. Every floating panel that carries text
/// (palette, dialogs, hover cards, find and prompt bars, page info,
/// popovers) is one of these, made with `Glass.makeOverlayPanel`, and
/// follows this Mac's material like the overlays without text (the drop
/// overlay, dock backdrop). A card (`isCard`: only `makeOverlayPanel(cardFill:
/// true)`, which no overlay uses since Leo 2026-10-21: glass, never solid)
/// also lays the ``CardMaterial`` on its glass or blur: the popup surface,
/// mostly opaque, with a visible rim, so its text keeps 4.5:1 over any
/// wallpaper or page (Lawrence 2026-10-20: hover cards were "too liquid
/// glassy"). Overlays without text keep the bare themed glass.
@MainActor
public final class OverlaySurfaceView: NSView {
    public private(set) var material: OverlayMaterial
    public let contentView = NSView()
    /// Panels take clicks and hovers; a pure overlay (the drop target, a
    /// HUD) lets them through to the views beneath.
    public let isInteractive: Bool
    /// A floating card that carries text: it draws the ``CardMaterial``
    /// fill and rim over its glass or blur. Overlays without text (the drop
    /// target, dock backdrop) are not cards and stay see-through.
    public let isCard: Bool
    private var materialView: NSView?
    private var tintView: NSView?
    /// How the glass is tinted: the theme's tint, or the shared neutral glass
    /// (``FloatingGlassStyle``) with its rim.
    public let tone: OverlayTone
    /// The gallery variant the floating glass takes (``OverlayGlassVariant/picked`` by default).
    public let glassVariant: OverlayGlassVariant
    /// The neutral glass's specular rim; nil for the theme tone and on the opaque material.
    public private(set) var rimView: GlassRimView?
    /// The theme's edge on Liquid Glass with no neutral rim (variant 1, the theme tone): one
    /// device-pixel stroke of the theme's card rim (the web's `--glass-edge`, `--cmux-card-rim`) over
    /// the glass's own edge, opaque so the system's dark outline under it never shows (Leo 2026-11-21,
    /// on the tab hover card: "has a black border... no bueno. no cohesiveness/theme synchronizing!").
    /// Nil on the other materials (their hairline is the theme separator already), on a card (its
    /// tint view draws the rim), clear glass and a surface that stands on its window.
    public private(set) var edgeView: ThemeEdgeView?
    private let reduceTransparency: ReduceTransparency
    /// The glass keeps its key-window look while its window is not key (``GlassPanelView``): a
    /// dialog's card, whose overlay panel gives key back as the dialog starts to fade out; the
    /// inactive grey frost lit the card up for the whole fade (the close flashed).
    /// The window's ``ActiveLookScope``; nil follows the key state.
    private let activeLook: ActiveLookScope?
    /// Pins one material (tests, `debug.drop_highlight`); nil follows this Mac.
    public var materialOverride: OverlayMaterial? {
        didSet { refreshMaterial() }
    }

    public var cornerRadius: CGFloat = Metrics.panelCornerRadius {
        didSet { if cornerRadius != oldValue { applyShape() } }
    }

    /// The edge the solid surface draws, in points: nil is the device-pixel hairline (a card's
    /// one-point rim), 0 draws none. The hover surfaces pick it from their look (``HoverSurfaceLook``).
    public var edgeWidth: CGFloat? {
        didSet { if edgeWidth != oldValue { applyShape() } }
    }

    /// The shadow the surface casts along its own shape, on every material (the tooltip's,
    /// ``Glass/makeTooltipGlass(cornerRadius:interactive:)``); nil casts none, as the overlays whose
    /// window or owner draws it.
    public var castShadow: Elevation? {
        didSet { if castShadow != oldValue { applyShadow() } }
    }

    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if castShadow != nil { applyShadow() }
    }

    /// The vibrancy fallback blurs what is behind the window instead of the window's own
    /// content: set it for a surface that is the whole content of a clear window of its own
    /// (a hover card), where a blur within the window has nothing under it. Liquid Glass and
    /// the solid surface ignore it.
    public var samplesBehindWindow = false {
        didSet { if samplesBehindWindow != oldValue { (materialView as? NSVisualEffectView)?.blendingMode = blending } }
    }

    private var blending: NSVisualEffectView.BlendingMode { samplesBehindWindow ? .behindWindow : .withinWindow }

    /// Clear Liquid Glass with no tint: the surface shows what is under it, marked only by the
    /// glass's lens (and a shadow its owner draws). For a piece of the window picked up over its
    /// own window (a dragged sidebar row), which carries no more text than it did in place (Leo
    /// 2026-10-23: "the workspaces on the sidebar, they become solid. I feel like they don't need
    /// to be solid when you pick them up"). The blur before macOS 26 and the Reduce Transparency
    /// surface are unchanged.
    public var isClear = false {
        didSet {
            guard isClear != oldValue else { return }
            (materialView as? GlassPanelView)?.style = glassStyle
            applyTheme()
        }
    }

    private var glassStyle: Glass.Style { isClear ? .clear : .regular }

    /// The glass level whose density the theme tint takes (``GlassLevel``). Popover by default,
    /// through ``ChromeTunables/glassOverlayTintStrength``; a panel that holds a long list over the
    /// transcript (Session Info) takes the denser chip level so the chat under it does not wash its
    /// text out. Neutral tones and the opaque material ignore it.
    public var tintLevel: GlassLevel = .popover {
        didSet { if tintLevel != oldValue { applyTheme() } }
    }

    /// No material of its own over a translucent window: the content stands on the window's own
    /// material and tint (glass, frost or plain see-through), as it did in place. For a dragged
    /// sidebar row, whose clear Liquid Glass still frosted the window under it (the ask-116775fd17
    /// capture: a lifted card at spread 9 over a sidebar at 40). Its owner sets it from the window's
    /// backdrop (`WindowBackdrop.dragsOnGlass`); the opaque material (Reduce Transparency) keeps
    /// the solid surface.
    public var standsOnWindow = false {
        didSet { if standsOnWindow != oldValue { rebuild() } }
    }

    /// Whether the surface draws no material now (``standsOnWindow`` on a non-opaque material).
    public var drawsNoMaterial: Bool { standsOnWindow && material != .opaque }

    /// Whether the surface is real Liquid Glass (`NSGlassEffectView`), which casts its own soft shadow and
    /// edge: a host that drew the popup shadow too laid a second, black one around it, a dark ring on a dark
    /// theme (Leo 2026-11-22, the tab hover card: "has a black border... no cohesiveness"; "doubled up
    /// glass/wack looking glass all over the place").
    public var castsSystemGlassShadow: Bool {
        !drawsNoMaterial && (materialView as? GlassPanelView)?.isLiquidGlass == true
    }

    /// `material` pins one material (tests, previews); nil follows
    /// `reduceTransparency` on this Mac.
    /// `tone` picks the theme tint (default) or the shared neutral glass with a rim.
    /// `glassVariant` is the look of floating neutral glass (toasts, dialogs, sheets); other tones ignore it.
    public init(material: OverlayMaterial? = nil, interactive: Bool = false,
                cornerRadius: CGFloat = Metrics.panelCornerRadius,
                card: Bool = false,
                reduceTransparency: ReduceTransparency = .shared, tone: OverlayTone = .theme,
                activeLook: ActiveLookScope? = nil, glassVariant: OverlayGlassVariant = .picked) {
        self.tone = tone
        self.glassVariant = glassVariant
        self.activeLook = activeLook
        materialOverride = material
        isInteractive = interactive
        isCard = card
        self.cornerRadius = cornerRadius
        self.reduceTransparency = reduceTransparency
        self.material = material ?? Self.systemMaterial(reduceTransparency, frost: tone.style?.castsShadow == true && glassVariant.prefersFrost)
        super.init(frame: .zero)
        wantsLayer = true
        contentView.translatesAutoresizingMaskIntoConstraints = true
        contentView.autoresizingMask = [.width, .height]
        rebuild()
        reduceTransparency.register(self)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override func hitTest(_ point: NSPoint) -> NSView? {
        isInteractive ? super.hitTest(point) : nil
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTheme()
    }

    /// Re-reads the material from this Mac's settings (Reduce Transparency).
    public func refreshMaterial() {
        let next = materialOverride ?? Self.systemMaterial(reduceTransparency, frost: floatingVariant?.prefersFrost == true)
        guard next != material else { return }
        material = next
        rebuild()
    }

    /// This Mac's material; `Glass.isLiquidGlassAvailable` also carries the
    /// Debug legacy-material switch.
    /// `frost`: the frosted blur stands where Liquid Glass would (``OverlayGlassVariant/frost``).
    private static func systemMaterial(_ reduceTransparency: ReduceTransparency, frost: Bool) -> OverlayMaterial {
        let system = OverlayMaterial.select(liquidGlassAvailable: Glass.isLiquidGlassAvailable,
                                            reduceTransparency: reduceTransparency.isEnabled)
        return frost && system == .liquidGlass ? .vibrancy : system
    }

    /// The variant when this is floating neutral glass (a style that casts a shadow), else nil.
    private var floatingVariant: OverlayGlassVariant? { tone.style?.castsShadow == true ? glassVariant : nil }

    private func rebuild() {
        // Moving the content out of the window resigns a focused field in it; it takes the keys back after.
        let focused = (window?.firstResponder as? NSView).flatMap { $0.isDescendant(of: contentView) ? $0 : nil }
        materialView?.removeFromSuperview()
        contentView.removeFromSuperview()
        tintView = nil
        let view: NSView
        switch drawsNoMaterial ? .opaque : material {
        case .liquidGlass:
            // A card's fill sits on the glass, under the content; the glass shows at its rim.
            let glass: GlassPanelView
            if isCard {
                let fill = NSView()
                fill.wantsLayer = true
                contentView.translatesAutoresizingMaskIntoConstraints = false
                fill.addSubview(contentView)
                NSLayoutConstraint.activate([
                    contentView.leadingAnchor.constraint(equalTo: fill.leadingAnchor),
                    contentView.trailingAnchor.constraint(equalTo: fill.trailingAnchor),
                    contentView.topAnchor.constraint(equalTo: fill.topAnchor),
                    contentView.bottomAnchor.constraint(equalTo: fill.bottomAnchor),
                ])
                glass = Glass.makePanel(content: fill, style: glassStyle, cornerRadius: cornerRadius, activeLook: activeLook)
                tintView = fill
            } else {
                glass = Glass.makePanel(content: contentView, style: glassStyle, cornerRadius: cornerRadius, activeLook: activeLook)
            }
            glass.translatesAutoresizingMaskIntoConstraints = true
            view = glass
        case .vibrancy:
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.blendingMode = blending
            effect.state = .active
            effect.wantsLayer = true
            // The Ghostty-derived tint sits on the blur, under the content.
            let tint = NSView(frame: effect.bounds)
            tint.wantsLayer = true
            tint.autoresizingMask = [.width, .height]
            tint.addSubview(contentView)
            effect.addSubview(tint)
            tintView = tint
            view = effect
        case .opaque:
            let plain = NSView()
            plain.wantsLayer = true
            plain.addSubview(contentView)
            view = plain
        }
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        // The glass panel lays its contentView out with constraints; out
        // of the glass it must size by its frame again.
        if material != .liquidGlass || drawsNoMaterial {
            contentView.translatesAutoresizingMaskIntoConstraints = true
            contentView.autoresizingMask = [.width, .height]
            tintView?.frame = view.bounds
            contentView.frame = view.bounds
        }
        // Below any view a caller added on the surface itself (the floating chat's grip).
        addSubview(view, positioned: .below, relativeTo: nil)
        materialView = view
        installRim()
        // A host that draws the popup shadow skips it on Liquid Glass (``castsSystemGlassShadow``).
        superview?.needsLayout = true
        if let focused, let window = focused.window { FocusRoute(.system, "an overlay rebuilt: keep its focused view").moveKeyboard(in: window, to: focused) }
        applyShape()
        applyTheme()
        // Content colors may depend on the material (a veil that only
        // glass needs): the content re-resolves them like on a theme change.
        let content = contentView
        ThemeRepaint.request(content, roots: { () -> [NSView] in [content] }, scope: nil, animated: false, layout: true, lazy: false)
    }

    /// The neutral tone's rim, above the material and the content; none on the opaque material.
    private func installRim() {
        guard let style = tone.style, material != .opaque, !drawsNoMaterial,
              material != .liquidGlass || floatingVariant?.drawsRim != false else {
            rimView?.removeFromSuperview()
            rimView = nil
            installEdge()
            return
        }
        edgeView?.removeFromSuperview()
        edgeView = nil
        let rim = rimView ?? GlassRimView(cornerRadius: cornerRadius, look: style.look(isDark: themeTokens.isDark))
        rim.frame = bounds
        rim.autoresizingMask = [.width, .height]
        rim.removeFromSuperview()
        addSubview(rim)
        rimView = rim
    }

    /// The theme edge over Liquid Glass that draws no rim of its own (``edgeView``).
    private func installEdge() {
        guard material == .liquidGlass, !isCard, !drawsNoMaterial else {
            edgeView?.removeFromSuperview()
            edgeView = nil
            return
        }
        let edge = edgeView ?? ThemeEdgeView(cornerRadius: cornerRadius)
        edge.frame = bounds
        edge.autoresizingMask = [.width, .height]
        edge.removeFromSuperview()
        addSubview(edge)
        edgeView = edge
    }

    private func applyShadow() {
        guard let layer else { return }
        guard let shadow = castShadow else {
            layer.shadowOpacity = 0
            layer.shadowPath = nil
            return
        }
        layer.masksToBounds = false
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = Float(shadow.alpha)
        layer.shadowRadius = shadow.layerRadius
        layer.shadowOffset = shadow.layerOffset(flipped: isFlipped)
        layer.shadowPath = CGPath(roundedRect: bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    }

    private func applyShape() {
        if castShadow != nil { applyShadow() }
        rimView?.cornerRadius = cornerRadius
        edgeView?.cornerRadius = cornerRadius
        // The content takes the surface's shape on every material. The blur and the solid
        // surface clip it already (their layer masks to bounds), but `NSGlassEffectView` never
        // clips its content view: a content background (`OverlayBackingView`'s veil) painted
        // square corners past the rounded glass (Lawrence 2026-10-27, the save-password bar).
        contentView.wantsLayer = true
        if let layer = contentView.layer {
            layer.cornerRadius = cornerRadius
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
        }
        if isCard, material == .liquidGlass, let layer = tintView?.layer {
            layer.cornerRadius = cornerRadius
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
            layer.borderWidth = Metrics.lineWidth(Self.cardRimWidth)
        }
        if let glass = materialView as? GlassPanelView {
            glass.cornerRadius = cornerRadius
        } else if let layer = materialView?.layer {
            layer.cornerRadius = cornerRadius
            layer.cornerCurve = .continuous
            layer.masksToBounds = true
            layer.borderWidth = drawsNoMaterial ? 0
                : edgeWidth.map { $0 == 0 ? 0 : Metrics.lineWidth($0) }
                ?? Metrics.lineWidth(isCard ? Self.cardRimWidth : 1 / max(window?.backingScaleFactor ?? 2, 1))
        }
    }

    /// A card's rim: one point, a clear line on every display.
    private static let cardRimWidth: CGFloat = 1

    /// Whether the surface draws the system's own material with no tint of ours: a style whose veil takes the
    /// theme's tint, while `appearance.matchSystemGlass` is on (the default; ``DesignSettings/matchSystemGlass``).
    /// Liquid Glass with no `tintColor` and no theme edge on macOS 26, so the system's Clear or Tinted look applies;
    /// the plain popover blur before it; the opaque surface under Reduce Transparency, as ever. Leo 2026-12-13: "it's
    /// also at a different glass intensity level than my apple settings. it hsould be able to jsut inherit those by
    /// default, switchable if desired".
    var followsSystemMaterial: Bool {
        tone.style?.veilTakesThemeTint == true && DesignSettings.shared.matchSystemGlass
    }

    /// Theme colors: the glass tint, or the fallback's Ghostty-derived fill
    /// and hairline. Never an accent color.
    public func applyTheme() {
        let look = tone.style?.look(isDark: themeTokens.isDark)
        rimView?.look = look ?? rimView?.look ?? FloatingGlassStyle.dialog.look(isDark: true)
        performWithTheme {
            let card = isCard ? cardMaterial : nil
            if drawsNoMaterial {
                materialView?.layer?.backgroundColor = nil
                materialView?.layer?.borderColor = nil
                return
            }
            let veil = tone.style.map { Palette.veil(of: $0) }
            switch material {
            case .liquidGlass:
                if let edgeView {
                    // Clear glass (a dragged row) shows only the lens, no drawn edge.
                    edgeView.isHidden = isClear || followsSystemMaterial
                    edgeView.color = Self.themeEdge(cardMaterial)
                }
                let untinted = followsSystemMaterial || tone.style.map { floatingVariant?.tintsGlass($0) == false } ?? false
                (materialView as? GlassPanelView)?.tintColor = isClear || untinted ? nil : veil ?? overlayTint
                if let card {
                    tintView?.layer?.backgroundColor = card.tint.nsColor.cgColor
                    tintView?.layer?.borderColor = Borders.color(card.rim.nsColor).cgColor
                }
            case .vibrancy:
                tintView?.layer?.backgroundColor = followsSystemMaterial && card == nil
                    ? nil : (card?.tint.nsColor ?? veil ?? overlayTint).cgColor
                // The neutral glass's rim replaces the hairline.
                materialView?.layer?.borderColor = look == nil
                    ? Borders.color(card?.rim.nsColor ?? Palette.separator).cgColor : NSColor.clear.cgColor
            case .opaque:
                materialView?.layer?.backgroundColor = Palette.popupSurface.cgColor
                materialView?.layer?.borderColor = Borders.color(card?.rim.nsColor ?? Palette.separator).cgColor
            }
        }
        applyShape()
    }

    /// The theme's edge as one opaque color: the card rim (the primary text at its rim alpha, the web's
    /// `--cmux-card-rim`) over the theme's popup fill, so it covers the glass's own outline.
    static func themeEdge(_ card: CardMaterial) -> NSColor {
        let rim = card.rim.nsColor
        return card.fill.nsColor.blended(withFraction: rim.alphaComponent, of: rim.withAlphaComponent(1)) ?? rim
    }

    /// The card material of the theme in effect (call inside `performWithTheme`).
    private var cardMaterial: CardMaterial {
        CardMaterial(ThemeContext.active ?? ThemeScope.app.tokens, lift: ChromeTunables.opaqueOverlayLift.value,
                     minimumOpacity: ChromeTunables.cardOpacity.value)
    }

    /// The theme's glass tint at the popover glass level (``GlassLevel/popover``), through the
    /// overlay tint strength tunable that defaults to it (1.25, a little denser than the theme tint
    /// so text over busy content stays readable; 1 is unchanged).
    private var overlayTint: NSColor {
        guard tintLevel == .popover else { return tintLevel.tint(Palette.glassTint) }
        return GlassLevel.scaled(Palette.glassTint, by: ChromeTunables.glassOverlayTintStrength.value)
    }
}

extension NSView {
    /// Paints this view, a system popover's content, with the solid popup
    /// surface of `scope`'s theme, so no text under the popover's vibrancy
    /// shows through. Call it each time the popover opens (it follows the
    /// theme then).
    public func fillWithPopupSurface(themeOf scope: NSView) {
        wantsLayer = true
        layer?.backgroundColor = scope.performWithTheme { Palette.popupSurface }.cgColor
    }

    /// The material of the overlay surface this view sits in, or nil
    /// outside one. Content that only glass needs (a legibility veil)
    /// checks it in its color hook, which reruns when the material changes.
    public var enclosingOverlayMaterial: OverlayMaterial? {
        var current = superview
        while let view = current {
            if let surface = view as? OverlaySurfaceView { return surface.material }
            current = view.superview
        }
        return nil
    }
}
