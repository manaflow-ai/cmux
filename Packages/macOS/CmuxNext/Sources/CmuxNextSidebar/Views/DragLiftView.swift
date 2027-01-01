import AppKit
import CmuxNextDesign
import QuartzCore

/// The row or group being dragged: a live row view with a shadow. In a
/// translucent window it draws no material of its own and stands on the
/// window's (`OverlaySurfaceView.standsOnWindow`), so a picked-up row stays as
/// see-through as it was in the list in every sidebar style (Leo 2026-10-23:
/// "they don't need to be solid when you pick them up"); clear Liquid Glass
/// still frosted it. An opaque window keeps the overlay surface (clear Liquid
/// Glass on macOS 26+, the frosted material before), Reduce Transparency the
/// solid one. It keeps its size and place: no lift scale (Lawrence 2026-10-20, u5506).
/// Multi-item drags show stacked cards behind it, peeking out below it only,
/// and a count badge.
final class DragLiftView: NSView {
    private let card = NSView()
    /// The card's background: the shared overlay material, never taking the pointer.
    let background: OverlaySurfaceView
    /// The card is glass (any overlay material but the opaque one).
    var isGlass: Bool { background.material != .opaque }
    private let content: NSView
    /// The card stands on the overlay material; false: the content alone (a Pin flight's picture of a row).
    private let hasSurface: Bool
    private(set) var stack: [NSView] = []
    private struct PeekMaskKey: Equatable {
        let back: CGRect
        let card: CGRect
        let radius: CGFloat
    }
    private var stackMaskKeys: [PeekMaskKey?] = []
    private struct BadgeMetricsKey: Equatable {
        let text: String
        let font: NSFont?
    }
    private var cachedBadgeSize: (key: BadgeMetricsKey, size: NSSize)?
    private var lastShadowKey: (bounds: CGRect, radius: CGFloat)?
    private let countBadge = ChromeLabel(labelWithString: "")
    let badgeBackground = NSView()
    private var lifted = false
    /// Landings started (`SidebarReorderLift.land`): only the last one's completion runs.
    var landings = 0
    /// A tall group's cut (`cap(to:fade:)`): the fading bottom edge over the content; nil shows it whole.
    private(set) var liftCap: SidebarLiftCap?

    /// `material` pins one overlay material (tests, galleries); nil follows this Mac. `surface` false: no material,
    /// the content alone (a picture that already draws its row's fill).
    init(content: NSView, count: Int, material: OverlayMaterial? = nil, surface: Bool = true) {
        self.content = content
        hasSurface = surface
        background = OverlaySurfaceView(material: material, interactive: false, cornerRadius: SidebarStyle.rowCornerRadius)
        background.isClear = true
        super.init(frame: .zero)
        card.wantsLayer = true
        card.layer?.cornerRadius = SidebarStyle.rowCornerRadius
        card.layer?.cornerCurve = Metrics.tabCornerCurve // one curve with the rows and tabs (`TabCornerCurve`)
        card.layer?.masksToBounds = true
        wantsLayer = true
        layer?.masksToBounds = false

        for depth in (1..<max(1, min(count, 3))).reversed() {
            let back = NSView()
            back.wantsLayer = true
            back.layer?.cornerRadius = SidebarStyle.rowCornerRadius
            back.layer?.cornerCurve = Metrics.tabCornerCurve // one curve with the rows and tabs (`TabCornerCurve`)
            back.layer?.borderWidth = Metrics.lineWidth(0.5)
            back.identifier = NSUserInterfaceItemIdentifier("\(depth)")
            addSubview(back)
            stack.append(back)
            stackMaskKeys.append(nil)
        }
        addSubview(card)
        if surface {
            card.addSubview(background)
            background.contentView.addSubview(content)
        } else {
            card.addSubview(content)
        }
        content.autoresizingMask = [.width, .height]

        if count > 1 {
            badgeBackground.wantsLayer = true
            badgeBackground.layer?.cornerCurve = .continuous
            countBadge.stringValue = "\(count)"
            countBadge.font = SidebarStyle.badgeFont
            countBadge.alignment = .center
            addSubview(badgeBackground)
            addSubview(countBadge)
        }
        layer?.shadowOpacity = 0
        layer?.shadowOffset = CGSize(width: 0, height: Metrics.space1)
        layer?.shadowRadius = Metrics.space2
        updateColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    /// A picture of the dragged rows: VoiceOver keeps the rows in the list, not a second selected copy.
    override func accessibilityChildren() -> [Any]? { [] }
    override func isAccessibilityElement() -> Bool { false }

    override func layout() {
        super.layout()
        card.frame = bounds
        background.frame = card.bounds
        content.frame = hasSurface ? background.contentView.bounds : card.bounds
        if let liftCap { liftCap.place(height: bounds.height, width: bounds.width, animated: false) }
        let radius = SidebarStyle.rowCornerRadius
        for (index, back) in stack.enumerated() {
            let depth = CGFloat(Int(back.identifier?.rawValue ?? "1") ?? 1)
            back.frame = bounds.insetBy(dx: Metrics.space2 * depth, dy: 0).offsetBy(dx: 0, dy: Metrics.space2 * depth)
            let cardInBack = convert(bounds, to: back)
            let maskKey = PeekMaskKey(back: back.bounds, card: cardInBack, radius: radius)
            if stackMaskKeys[index] != maskKey || back.layer?.mask == nil {
                if let existing = back.layer?.mask as? CAShapeLayer {
                    existing.frame = back.bounds
                    existing.path = Self.peekMaskPath(back: back.bounds, card: cardInBack, radius: radius)
                } else {
                    back.layer?.mask = Self.peekMask(back: back.bounds, card: cardInBack)
                }
                stackMaskKeys[index] = maskKey
            }
        }
        if countBadge.superview != nil {
            let badgeKey = BadgeMetricsKey(text: countBadge.stringValue, font: countBadge.font)
            let size: NSSize
            if let cached = cachedBadgeSize, cached.key == badgeKey {
                size = cached.size
            } else {
                size = countBadge.intrinsicContentSize
                cachedBadgeSize = (badgeKey, size)
            }
            let h = SidebarStyle.badgeHeight + Metrics.space1
            let w = max(h, size.width + Metrics.space4)
            badgeBackground.frame = NSRect(x: bounds.maxX - w + Metrics.space3, y: -h / 2, width: w, height: h)
            badgeBackground.layer?.cornerRadius = Metrics.chipCornerRadius(height: h)
            countBadge.frame = NSRect(x: badgeBackground.frame.minX, y: badgeBackground.frame.midY - size.height / 2, width: w, height: size.height)
        }
        guard let layer else { return }
        // The shadow keeps the card's shape: `morph` springs it with the size.
        // The model always holds the current shape; a running spring (morph) keeps showing its own path until it ends there.
        if lastShadowKey?.bounds != bounds || lastShadowKey?.radius != radius || layer.shadowPath == nil {
            Motion.sidebar.transaction(nil) { layer.shadowPath = shadowPath(bounds) }
            lastShadowKey = (bounds, radius)
        }
    }

    private static func peekMaskPath(back: CGRect, card: CGRect, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addRect(back)
        path.addRoundedRect(in: card, cornerWidth: radius, cornerHeight: radius)
        return path
    }

    /// A stacked card's mask: all of it but the part under the front card, which the clear glass
    /// would show through.
    static func peekMask(back: CGRect, card: CGRect) -> CAShapeLayer {
        let mask = CAShapeLayer()
        mask.frame = back
        mask.path = peekMaskPath(back: back, card: card, radius: SidebarStyle.rowCornerRadius)
        mask.fillRule = .evenOdd
        return mask
    }

    private func shadowPath(_ rect: CGRect) -> CGPath {
        CGPath(roundedRect: rect, cornerWidth: SidebarStyle.rowCornerRadius, cornerHeight: SidebarStyle.rowCornerRadius, transform: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateColors()
    }

    private func updateColors() {
        let backdrop = WindowBackdrop.dragPreview(themeScope)
        background.standsOnWindow = backdrop.dragsOnGlass
        performWithTheme {
            layer?.shadowColor = Palette.shadow.cgColor
            // Over glass the card drew no material, so the rows it slides over showed through it and their
            // text overlapped the lifted row's (Lawrence 2026-11-23). It now takes the same thicker piece of
            // the window's glass a lifted tab does (`dragLiftFill`): still tinted glass, rows under it quiet.
            // glass-opaque-allow: `dragLiftFill` keeps it translucent over glass; solid only in an opaque window.
            card.layer?.backgroundColor = backdrop.dragsOnGlass
                ? backdrop.dragLiftFill(Palette.elevatedBackground).cgColor : nil
            for back in stack {
                back.layer?.backgroundColor = Palette.elevatedBackground.withAlphaComponent(0.85).cgColor
                back.layer?.borderColor = Palette.separator.cgColor
            }
            badgeBackground.layer?.backgroundColor = Palette.textPrimary.cgColor
            countBadge.textColor = Palette.textOnPrimary
        }
    }

    /// Lifted: the one popover shadow (PopupStyle). Landing: it fades as the card settles.
    func setLifted(_ lifted: Bool, animated: Bool) {
        guard lifted != self.lifted, let layer else { return }
        self.lifted = lifted
        let elevation = PopupStyle.elevation2
        let opacity: Float = lifted ? Float(elevation.alpha) : 0
        let radius = elevation.layerRadius
        let offset = elevation.layerOffset(flipped: true)
        guard animated else {
            Motion.sidebar.transaction(nil) {
                layer.shadowOpacity = opacity
                layer.shadowRadius = radius
                layer.shadowOffset = offset
            }
            return
        }
        // Each property fades from what is on screen, so a quick drop during
        // the lift continues from the current shadow.
        // The card stays its size and in place: only the shadow lifts (u5506 dropped the 1.03 scale).
        Motion.sidebar.set(layer, "shadowOpacity", to: opacity, fade: .lift)
        Motion.sidebar.set(layer, "shadowRadius", to: radius, fade: .lift)
        Motion.sidebar.set(layer, "shadowOffset", to: NSValue(size: offset), fade: .lift)
    }

    /// Springs the card to `frame` (the shape the drop will take: a list row,
    /// a tile, a group member) with the one move spring (DESIGN "Drag feel" 2).
    /// The model frame changes at once and additive springs carry what is on
    /// screen from the old frame, so the pointer follow (model origin only)
    /// keeps composing with the morph and nothing jumps. Reduce Motion: a
    /// crossfade instead of the shape spring.
    func morph(to frame: NSRect) {
        guard frame != self.frame else { return }
        let layers = ([layer, card.layer, background.layer, content.layer]
            + background.subviews.map(\.layer)).compactMap { $0 }
        let before = layers.map { ($0, $0.position, $0.bounds.size) }
        let oldBounds = bounds
        let startPath = layer?.presentation()?.shadowPath ?? layer?.shadowPath
        let capStart = liftCap.map { $0.mask.position }
        Motion.withoutAnimation {
            self.frame = frame
            layoutSubtreeIfNeeded()
        }
        // The cut's fading edge rides on the card's bottom, on the same spring (it moves past the rows when the
        // card grows back to the whole group).
        if let cap = liftCap, let capStart {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cap.mask.position = capStart
            CATransaction.commit()
            cap.place(height: frame.height, width: frame.width, animated: Motion.sidebar.animatesMovement(in: window))
        }
        guard Motion.sidebar.animatesMovement(in: window) else {
            if let layer { Motion.sidebar.set(layer, "opacity", to: Float(alphaValue), fade: .crossfade, from: Float(alphaValue) * 0.4) }
            return
        }
        morphs += 1
        // The shadow's shape springs with the card's size (one spring, from the shape on screen).
        if let layer, frame.size != oldBounds.size {
            Motion.sidebar.set(layer, "shadowPath", to: shadowPath(CGRect(origin: .zero, size: frame.size)), spring: .move,
                       from: startPath ?? shadowPath(oldBounds))
        }
        for (layer, position, size) in before {
            let dp = NSValue(point: NSPoint(x: position.x - layer.position.x, y: position.y - layer.position.y))
            let ds = NSValue(size: NSSize(width: size.width - layer.bounds.width, height: size.height - layer.bounds.height))
            for (path, delta, zero) in [("position", dp, NSValue(point: .zero)), ("bounds.size", ds, NSValue(size: .zero))] {
                let animation = Motion.sidebar.springAnimation(.move, path, from: delta, to: zero)
                animation.isAdditive = true
                layer.add(animation, forKey: "morph.\(path).\(morphs)")
            }
        }
    }

    private var morphs = 0

    /// Cuts the card to `height` (a tall group's header and first rows), at once: the card is its cut in the frame
    /// it lifts in, and the rows past the cut fade under a `fade` tall bottom edge (`SidebarLiftCap`). A later
    /// `morph` to the whole group's height (a landing) shows every row again, on the move spring. Does nothing for
    /// a card already that short.
    ///
    /// The cut used to run on the move spring from the whole group's size (user 2026-12-08: "there is still a
    /// considerable delay before the drag follows my cursor for the first time", spelling corrected). The card was
    /// made as tall as the group, a thousand rows' height of surface for a thousand members, and for the spring's
    /// time it was not the group under the pointer: an empty surface that grew, a shadow as tall as the list under
    /// it, and member rows from the group's far end passing through it. No layer of the card springs at the lift
    /// now and none is ever taller than the cut while the card is held: the card is laid out for the first time
    /// here, at its cut.
    func cap(to height: CGFloat, fade: CGFloat) {
        guard height < bounds.height - 0.5, liftCap == nil else { return }
        let cap = SidebarLiftCap(full: bounds.height, fade: fade)
        content.wantsLayer = true
        content.layer?.mask = cap.mask
        liftCap = cap
        Motion.withoutAnimation {
            setFrameSize(NSSize(width: frame.width, height: height))
            layoutSubtreeIfNeeded() // `layout` puts the fading edge at the card's bottom and the shadow on its shape
        }
    }

    /// The card's picture for a drag that leaves the list (`SidebarDragHandoff.image`, the window drag's ghost): the
    /// content alone, in the card's shape, a cut group's last rows fading under its bottom edge as they do on the card.
    ///
    /// The surface is left out. The picture used to be the whole card's layer tree drawn into a bitmap, and the
    /// surface's layers went with it: Liquid Glass, which only the render server draws, came out as one white shape
    /// over the rows (user 2026-12-08: "group i was dragging goes white all of a sudden too", spelling corrected).
    /// The ghost stands the picture on glass of its own (`isGlass`). AppKit pictures the content (`cacheDisplay`),
    /// without the cut's mask: the fade is drawn here.
    private nonisolated static let srgbSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private static let fadeGradient = CGGradient(colorsSpace: nil, colors: [CGColor(gray: 0, alpha: 0), CGColor(gray: 0, alpha: 1)] as CFArray, locations: nil)

    func picture() -> CGImage? {
        let size = content.bounds.size
        guard size.width >= 1, size.height >= 1, let rep = content.bitmapImageRepForCachingDisplay(in: content.bounds) else { return nil }
        let mask = content.layer?.mask
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.layer?.mask = nil
        content.cacheDisplay(in: content.bounds, to: rep)
        content.layer?.mask = mask
        CATransaction.commit()
        guard let rows = rep.cgImage,
              let context = CGContext(data: nil, width: rows.width, height: rows.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: Self.srgbSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        // In points, y up: the card's bottom edge is y 0.
        context.scaleBy(x: CGFloat(rows.width) / size.width, y: CGFloat(rows.height) / size.height)
        let frame = CGRect(origin: .zero, size: size)
        let radius = min(SidebarStyle.rowCornerRadius, size.width / 2, size.height / 2)
        context.addPath(CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        context.draw(rows, in: frame)
        // A cut card: clear at its bottom edge, whole `fade` above it (`SidebarLiftCap`).
        if let cap = liftCap, size.height < cap.full - 0.5,
           let gradient = Self.fadeGradient {
            context.clip(to: CGRect(x: 0, y: 0, width: size.width, height: cap.fade))
            context.setBlendMode(.destinationIn)
            context.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: cap.fade), options: [])
        }
        return context.makeImage()
    }

    /// Dims the card when the current hover position cannot accept the drop.
    func setRefused(_ refused: Bool) {
        let target: CGFloat = refused ? 0.55 : 1
        guard alphaValue != target else { return }
        Motion.feedback.animate(.hover, in: self) { animator().alphaValue = target }
    }
}
