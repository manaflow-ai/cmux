import AppKit
import CmuxNextDesign
import QuartzCore

/// The omnibar's rounded background (`OmnibarGlassLook`): at rest the flat
/// theme fill (the default), the glass material or nothing (transparent); a
/// hover lift; a neutral ring while editing; and the plain card fill while it
/// is the top of the suggestion card (the card is opaque, so the bar joins
/// it).
final class OmnibarPillView: NSView {
    enum State { case idle, editing, card }

    /// Focus, blur and the card switch the look at once, on the frame of the
    /// press, as Chrome's omnibox does; only the pointer's hover eases. A
    /// fade here kept the focusing click's editing fill from showing for
    /// several frames after the press (omnibar mouse-down latency).
    var state: State = .idle { didSet { if oldValue != state { refresh(animated: false) } } }
    /// Frameless omnibar inside the rounded shell whenever the bar sits in its own row below the tabs.
    private var isFramelessShell: Bool {
        look.material == .off && look.backgroundOpacity == 0
            && !BrowserTabRowField.isInTabRow(self) && CornerFlush.isShellActive
    }
    /// At rest a browser chrome's bar takes this share of the selected tab's fill, and the tab's corners: the whole
    /// fill in its own row under the tabs (Lucas 2026-12-04: the tab drew #212327 and the bar #25272B, "make sure that
    /// all of these are the same colour"), and in the tab row the share the tabs keep in a window that is not main.
    /// Nil: the bar's own fill and corners (no bar of the app asks for them now).
    var tabFillShare: CGFloat? = 1 { didSet { if oldValue != tabFillShare { refresh(animated: false) } } }

    /// On a 1/255 alpha step, as the tab's pill (``NSColor/onByteAlpha``): #212326 in the default dark theme, in the
    /// strip, in the vertical tab list and here.
    private var tabFill: NSColor? { tabFillShare.map { Palette.selectionFill.withAlphaComponent(Palette.selectionFill.alphaComponent * $0).onByteAlpha } }

    /// Where the pointer is now (`OmnibarPointer`): a hide, a tab switch or
    /// a window change under a still pointer clears it.
    private var hover: PointerHover?
    private var isHovering: Bool { hover?.isHovering ?? false }
    /// The bar shows again and has not been laid out since: its frame is the one it left with (a field that left the
    /// tab row is across the pane's top, under the tabs), so it reads no hover from it.
    private var awaitsLayout = false
    /// The bar reads its hover when it is laid out, not when it shows: while a field can sit in the tab row
    /// (``OmnibarPlacement``). The shipped placement reads it as it shipped.
    private var hoversAtLayout: Bool { OmnibarPlacement.current != .separate }
    /// Whether the pointer is over the bar (`debug.omnibar`).
    var debugHovering: Bool { isHovering }
    /// The pointer came onto the bar (true) or left it: the bar shows its quiet icons then (`AddressBarView`).
    var onHoverChange: ((Bool) -> Void)?
    /// A fill, ring or shadow animation is still running on the bar's layer.
    var debugIsFading: Bool { !(layer?.animationKeys() ?? []).isEmpty }
    /// The look in effect; follows cmux.json live.
    private(set) var look = OmnibarGlassLook.current {
        didSet {
            guard oldValue != look else { return }
            rebuildMaterial()
            onLookChange?()
        }
    }
    /// The look changed (cmux.json `browser.omnibar`): the ink on the bar follows the new material (`AddressBarView`).
    var onLookChange: (() -> Void)?
    /// The glass under the bar, built while the look has a material.
    private var glass: GlassPanelView?
    /// Ends with the view (the loop holds it weakly).
    private var lookLoop: ObservationLoop?
    /// The editing ring, drawn inset inside the bar's bounds with the bar's own corner radius so
    /// it never bleeds into the tab strip or adjacent toolbar buttons (matches the New Tab omnibar).
    private let ringLayer = CALayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = false
        ringLayer.cornerCurve = .continuous
        ringLayer.zPosition = 1
        // motion: allow the ring's width fades in `refresh`'s Motion.feedback transaction; its frame follows the bar at once.
        ringLayer.actions = ["bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "hidden": NSNull()]
        layer?.addSublayer(ringLayer)
        rebuildMaterial()
        // The bar's hover eases in and clears at once (`ChromeHover.fade`).
        hover = PointerHover(self) { [weak self] hovering in
            self?.refresh(animated: true, fade: ChromeHover.fade(showing: hovering))
            self?.onHoverChange?(hovering)
        }
        hover?.isHoverable = { [weak self] in self?.awaitsLayout == false }
        lookLoop = ObservationLoop { [weak self] in
            let next = OmnibarGlassLook.current
            _ = OmnibarPlacement.current
            _ = DesignSettings.shared.chromeStyle
            _ = CornerFlush.current
            _ = TabLayoutStyle.current
            guard let self else { return }
            if self.look != next {
                self.look = next
            } else {
                self.refresh(animated: false)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Never clips: AppKit turns clipping on whenever the backing layer's corner radius is set
    /// (`-[NSViewBackingLayer setCornerRadius:]` calls `_mightNeedViewToClipToBounds`), which hid the editing ring drawn
    /// outside the bounds. The fill rounds by its own corner radius and the glass masks itself (`GlassPanelView`).
    override var clipsToBounds: Bool {
        get { false }
        set {} // swiftlint:disable:this unused_setter_value
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    // Hover is the pill's frame under the pointer (the bar above it takes
    // the clicks); hiding with the pane or leaving the window clears it.
    override func viewDidHide() {
        super.viewDidHide()
        hover?.refresh()
        applyShape()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        if hoversAtLayout { (awaitsLayout, needsLayout) = (true, true) } else { hover?.refresh() }
        applyShape()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Out of a window, the ring leaves the pane's layer with the bar.
        if window == nil { ringLayer.removeFromSuperlayer() }
        if window == nil || !hoversAtLayout { hover?.refresh() } else { (awaitsLayout, needsLayout) = (true, true) }
        // A theme repaint skips a pill outside the window (a dark-to-dark
        // theme switch brings no appearance change on return).
        refresh(animated: false)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        // Reduce Transparency may have changed since the material was built.
        if drawsGlass != (glass != nil) { rebuildMaterial() } else { refresh(animated: false) }
    }

    override func layout() {
        super.layout()
        applyShape()
        guard awaitsLayout || hoversAtLayout else { return }
        awaitsLayout = false
        hover?.refresh() // the bar is at its place: it showed again, or took a new size under a pointer that did not move
    }

    /// Glass draws only with a material and without Reduce Transparency.
    private var drawsGlass: Bool { look.drawsGlass }

    private func rebuildMaterial() {
        if drawsGlass {
            let style: Glass.Style = look.material == .clear ? .clear : .regular
            if let glass {
                glass.style = style
            } else {
                let panel = GlassPanelView(style: style, cornerRadius: 0) // glass-level-allow: the omnibar's material and tint are the browser.omnibar look setting (OmnibarGlass), not a fixed level
                panel.translatesAutoresizingMaskIntoConstraints = false
                addSubview(panel, positioned: .below, relativeTo: nil)
                NSLayoutConstraint.activate([
                    panel.leadingAnchor.constraint(equalTo: leadingAnchor),
                    panel.trailingAnchor.constraint(equalTo: trailingAnchor),
                    panel.topAnchor.constraint(equalTo: topAnchor),
                    panel.bottomAnchor.constraint(equalTo: bottomAnchor),
                ])
                glass = panel
            }
        } else {
            glass?.removeFromSuperview()
            glass = nil
        }
        applyShape()
        refresh(animated: false)
    }

    /// The flat fill's state now.
    private var barState: AddressBarSurface.State { isHovering ? .hover : .rest }

    /// `debug.omnibar` `pointer.bar_style`: the resolved look (fill RGBA in
    /// sRGB 0...1, corner radius, ring width, state and material).
    var debugStyle: [String: Any] {
        let fill = layer?.backgroundColor.flatMap { NSColor(cgColor: $0)?.usingColorSpace(.sRGB) }
        let rgba: [Double] = fill.map { [$0.redComponent, $0.greenComponent, $0.blueComponent, $0.alphaComponent].map(Double.init) } ?? [0, 0, 0, 0]
        let coverage = performWithTheme { Palette.addressBar.resolvedCoverage(look.backgroundOpacity) }
        return ["fill": rgba, "corner_radius": Double(layer?.cornerRadius ?? 0), "ring_width": Double(ringLayer.borderWidth),
                "state": state == .idle ? barState.rawValue : (state == .card ? "card" : "editing"), "material": look.material.rawValue,
                "background_opacity": look.backgroundOpacity, "resolved_coverage": coverage, "glass": glass != nil]
    }

    /// The ring's host layer and its frame in that layer, for tests.
    var debugRing: (host: CALayer?, frame: CGRect) { (ringLayer.superlayer, ringLayer.frame) }

    /// The ring inset inside the bar's own bounds while editing: out of editing it leaves the layer,
    /// so a bar that blurs, moves to another pane or hides leaves no ring behind.
    private func placeRing(radius: CGFloat) {
        guard state == .editing, !isFramelessShell, window != nil, let hostLayer = layer else {
            ringLayer.removeFromSuperlayer()
            return
        }
        if ringLayer.superlayer !== hostLayer {
            ringLayer.removeFromSuperlayer()
            hostLayer.addSublayer(ringLayer)
        }
        ringLayer.zPosition = 1
        ringLayer.frame = bounds
        ringLayer.cornerRadius = radius
        ringLayer.isHidden = isHiddenOrHasHiddenAncestor
    }

    private func applyShape() {
        // Open, the pill is the card's top: it takes the card's corner, so its fill does not square off the card's
        // rounder top corners (`OmnibarStyle.cardCornerRadius`).
        // In the tab row the bar is a tab: the tab's radius and its corner curve (`TabStripMetrics.cornerRadius`).
        // A radius the person set for the bar (`browser.omnibar.cornerRadius`) wins over the tab's.
        let framelessCard = isFramelessShell && state == .editing
        let asTab = tabFillShare != nil && state != .card && !framelessCard && look.cornerRadius == nil
            && !(CornerFlush.isShellActive && OmnibarPlacement.current == .separate)
        let height = bounds.height > 0 ? bounds.height : OmnibarStyle.barHeight
        let radius = (state == .card || framelessCard) ? OmnibarStyle.cardCornerRadius
            : asTab ? OmnibarStyle.tabCornerRadius(height: height)
            : look.resolvedCornerRadius(barHeight: height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let curve: CALayerCornerCurve = framelessCard ? .circular : (asTab ? Metrics.tabCornerCurve : .continuous)
        for shape in [layer, ringLayer] { shape?.cornerCurve = curve }
        layer?.cornerRadius = radius
        glass?.cornerRadius = radius
        placeRing(radius: radius)
        if (look.shadow && drawsGlass && state != .card) || framelessCard {
            // The raised elevation step (PopupStyle.elevation2), as every floating surface.
            let elevation = PopupStyle.elevation2
            layer?.shadowOpacity = Float(elevation.alpha)
            layer?.shadowRadius = elevation.layerRadius
            layer?.shadowOffset = elevation.layerOffset()
            layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
        } else {
            layer?.shadowOpacity = 0
            layer?.shadowPath = nil
        }
        CATransaction.commit()
    }

    /// `fade`: how the ring shows on a hover change (`ChromeHover.fade`); a
    /// state change (editing, card) eases. The fill eases in and out
    /// (`ChromeHover.paint`).
    func refresh(animated: Bool, fade: MotionFade? = .hover) {
        let frameless = isFramelessShell
        let ring = state == .editing && !frameless ? OmnibarStyle.ringWidth : 0
        let glassy = drawsGlass && state != .card
        glass?.isHidden = !glassy
        Motion.feedback.transaction(animated ? fade : nil) {
            performWithTheme {
                let fill: NSColor
                var borderWidth: CGFloat = 0
                if glassy {
                    // The glass draws the surface; the layer adds only the
                    // hover lift over it.
                    fill = isHovering && state == .idle ? OmnibarStyle.chipHoverFill : .clear
                    glass?.tintColor = look.tintColor(boost: state == .editing ? 0.15 : 0)
                    layer?.shadowColor = Palette.shadow.cgColor
                } else if look.material == .transparent {
                    // Flat and clear: no fill at rest or while editing (the
                    // ring shows focus); on hover the toolbar buttons' see-through
                    // hover fill, not the opaque lift; the opaque card top.
                    fill = switch state {
                    case .idle: isHovering && DesignSettings.shared.showsHoverFills ? Palette.hoverFill : .clear
                    case .editing: .clear
                    case .card: OmnibarStyle.cardFill
                    }
                } else if frameless {
                    // Bare / borderless omnibar in the rounded shell: transparent at rest on New Tab, active-tab pill
                    // fill and transparency on loaded browser pages, unified 1 pt card when editing, clear under
                    // OmnibarCardTopView when the suggestion dropdown is open.
                    switch state {
                    case .idle:
                        if isInNewTabRow {
                            fill = (isHovering && DesignSettings.shared.showsHoverFills) ? Palette.hoverFill : .clear
                        } else if isHovering, DesignSettings.shared.showsHoverFills {
                            fill = Palette.pressedFill
                        } else {
                            let highlighted = (tabFillShare ?? 1) >= 1
                            let shellDark = TabLayoutStyle.current == .shell && OmnibarStyle.isDarkTheme
                            fill = shellDark ? Palette.shellActiveTabFill(highlighted: highlighted) : (tabFill ?? Palette.selectionFill)
                        }
                    case .editing:
                        fill = OmnibarStyle.cardFill
                        borderWidth = Metrics.lineWidth(1)
                        layer?.borderColor = OmnibarStyle.cardBorder.cgColor
                        layer?.shadowColor = Palette.shadow.cgColor
                    case .card:
                        // OmnibarCardTopView directly underneath draws the unified fill, shadow and 3-sided border.
                        fill = .clear
                    }
                } else if look.backgroundOpacity == 0 {
                    // Bare / borderless flat bar outside cornerFlush: transparent on New Tab, active-tab fill on browser pages.
                    fill = switch state {
                    case .idle:
                        if isInNewTabRow {
                            (isHovering && DesignSettings.shared.showsHoverFills) ? Palette.hoverFill : .clear
                        } else {
                            (isHovering && DesignSettings.shared.showsHoverFills) ? Palette.pressedFill : (tabFill ?? Palette.selectionFill)
                        }
                    case .editing: Palette.elevatedBackground
                    case .card: OmnibarStyle.cardFill
                    }
                } else {
                    // Explicit opaque coverage (`browser.omnibar.backgroundOpacity > 0`).
                    fill = state == .idle ? OmnibarStyle.barFill(barState, coverage: look.backgroundOpacity) : OmnibarStyle.cardFill
                }
                // The backing layer takes no implicit action, so the fill
                // fades with an explicit animation: it eases between rest,
                // hover and editing (Reduce Motion: at once); the card top
                // shows at once with the card.
                if let layer {
                    ChromeHover.paint(layer, fill.alphaComponent > 0 ? fill : nil, animated: animated && state != .card, clearing: .hover)
                    layer.borderWidth = borderWidth
                }
                ringLayer.borderColor = OmnibarStyle.ring.cgColor
            }
            ringLayer.borderWidth = Metrics.lineWidth(ring)
        }
        applyShape()
    }
}

/// The part of the suggestion card behind the bar: the bar's own frame and
/// corners, rounded at the top only. The dropdown panel continues it below
/// the bar, so bar and rows read as one card. With the toolbar at the bottom
/// (`browser.toolbarPosition`) the card opens upward: rounded at the bottom
/// only, the rows above.
final class OmnibarCardTopView: NSView {
    let card = CALayer()
    private let shadowClip = CALayer()
    private let shadowCaster = CALayer()
    private let borderLayer = CAShapeLayer()
    /// The rows sit above the bar.
    var opensUpward = false {
        didSet { if opensUpward != oldValue { needsLayout = true } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = false
        shadowClip.masksToBounds = true
        shadowClip.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "hidden": NSNull()]
        shadowCaster.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "shadowPath": NSNull(), "shadowColor": NSNull()]
        let elevation = PopupStyle.elevation2
        for target in [card, shadowCaster] {
            target.shadowOpacity = Float(elevation.alpha)
            target.shadowRadius = elevation.layerRadius
            target.shadowOffset = elevation.layerOffset()
        }
        shadowClip.addSublayer(shadowCaster)
        card.cornerCurve = .continuous
        card.maskedCorners = [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        card.actions = ["frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "cornerRadius": NSNull(), "shadowOpacity": NSNull()]
        borderLayer.fillColor = nil
        borderLayer.lineCap = .butt
        borderLayer.lineJoin = .round
        borderLayer.zPosition = 2
        borderLayer.actions = ["path": NSNull(), "frame": NSNull(), "bounds": NSNull(), "position": NSNull(), "strokeColor": NSNull(), "lineWidth": NSNull()]
        layer?.addSublayer(shadowClip)
        layer?.addSublayer(card)
        layer?.addSublayer(borderLayer)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let unified = OmnibarStyle.drawsUnifiedCardBorder
        let radius = OmnibarStyle.cardCornerRadius
        card.frame = bounds
        card.cornerCurve = unified ? .circular : .continuous
        card.cornerRadius = radius
        // The corners away from the rows (the layer's y points up).
        card.maskedCorners = opensUpward ? [.layerMinXMinYCorner, .layerMaxXMinYCorner] : [.layerMinXMaxYCorner, .layerMaxXMaxYCorner]
        if unified {
            card.shadowOpacity = 0
            card.shadowPath = nil
            let bleed: CGFloat = 48
            shadowClip.isHidden = false
            shadowClip.frame = opensUpward
                ? CGRect(x: -bleed, y: -bleed, width: bounds.width + 2 * bleed, height: bounds.height + bleed)
                : CGRect(x: -bleed, y: 0, width: bounds.width + 2 * bleed, height: bounds.height + bleed)
            shadowCaster.frame = opensUpward
                ? CGRect(x: bleed, y: bleed, width: bounds.width, height: bounds.height + 40)
                : CGRect(x: bleed, y: -40, width: bounds.width, height: bounds.height + 40)
            shadowCaster.shadowPath = CGPath(roundedRect: shadowCaster.bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
            let lineWidth = Metrics.lineWidth(1)
            borderLayer.frame = bounds
            borderLayer.lineWidth = lineWidth
            borderLayer.path = OmnibarStyle.openSeamBorderPath(in: bounds, radius: radius, lineWidth: lineWidth, openBottom: !opensUpward)
        } else {
            shadowClip.isHidden = true
            borderLayer.path = nil
            card.shadowOpacity = Float(PopupStyle.elevation2.alpha)
            // Extend the shadow shape past the seam toward the rows, so no line shows
            // between the two halves (the panel of rows casts no shadow of its own).
            let shape = CGRect(x: 0, y: opensUpward ? 0 : -40, width: bounds.width, height: bounds.height + 40)
            card.shadowPath = CGPath(roundedRect: shape, cornerWidth: radius, cornerHeight: radius, transform: nil)
        }
        CATransaction.commit()
        refresh()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }

    private func refresh() {
        performWithTheme {
            card.backgroundColor = OmnibarStyle.cardFill.cgColor
            shadowCaster.shadowColor = Palette.shadow.cgColor
            borderLayer.strokeColor = OmnibarStyle.cardBorder.cgColor
        }
    }
}
