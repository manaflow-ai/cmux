public import AppKit
public import QuartzCore
public import CmuxNextDesignTokens

/// The one status indicator every surface draws (sidebar rows and group
/// headers, sidebar section items, tabs, Home, pane headers). It owns one
/// plain CALayer (`layer`) so the layer-only tab strip can host it as
/// cheaply as views can (`StatusIndicatorView` wraps it); the host adds
/// `layer` and sets `frame`. Sublayers exist only while a glyph
/// needs them; every animation runs in the render server and is removed as
/// soon as the plan has none, so an idle or hidden indicator costs no frames
/// and no wakeups.
@MainActor
public final class StatusIndicatorLayer {
    /// The host adds this to its layer tree.
    public let layer = CALayer()
    /// Resolved colors, set by the host inside its theme scope.
    public struct Colors: Equatable {
        public var loading: CGColor
        public var attention: CGColor
        public var danger: CGColor
        public var success: CGColor
        /// Agent work (`Tint.accent`); the loading color when nil.
        public var accent: CGColor?
        /// The working dot (`Tint.working`, the theme accent); `accent` when nil.
        public var working: CGColor?

        public init(loading: CGColor, attention: CGColor, danger: CGColor, success: CGColor, accent: CGColor? = nil,
                    working: CGColor? = nil) {
            self.loading = loading
            self.attention = attention
            self.danger = danger
            self.success = success
            self.accent = accent
            self.working = working
        }

        /// The theme's colors (call inside `performWithTheme` / a theme
        /// scope). `color` overrides the loading color
        /// (`appearance.statusIndicator.color`).
        public static func current(loading color: ThemeRGB?) -> Colors {
            var colors = Colors(loading: color?.nsColor.cgColor ?? Palette.textSecondary.cgColor,
                                attention: Palette.statusAttention.cgColor, // the one needs-input dot
                                danger: Palette.danger.cgColor,
                                success: Palette.success.cgColor,
                                accent: Palette.textPrimary.cgColor,
                                working: Palette.accentFill.cgColor)
            colors.spinner = ThemeContext.active?.spinnerInk.nsColor.cgColor
            return colors
        }

        /// The sidebar's status colors (Lawrence msg 11983: "blue, orange/yellow for needs attention,
        /// and red for errors"): unread ``Palette/statusUnread`` and errors ``Palette/statusError``,
        /// the system colors, so light and dark match and each color means one thing in every row.
        /// Needs attention is ``Palette/statusAttention`` in every host already (`current`), the
        /// tab strip's yellow dot. Call inside the host's drawing appearance.
        /// - Parameter color: Overrides the loading color (`appearance.statusIndicator.color`).
        /// - Returns: The theme's colors with the unread and error colors replaced.
        public static func status(loading color: ThemeRGB?) -> Colors {
            var colors = current(loading: color)
            colors.danger = Palette.statusError.cgColor
            colors.unread = Palette.statusUnread.cgColor
            return colors
        }

        /// The unread dot's color; nil draws ``Palette/notificationBlue``.
        public var unread: CGColor?

        /// The spinner's color (``ThemeTokens/spinnerInk``, set in a theme scope); nil draws
        /// `accent` (else `loading`) at 66%.
        public var spinner: CGColor?

        /// The default unread dot: ``Palette/notificationBlue``.
        static var defaultUnread: CGColor { Palette.notificationBlue.cgColor }

        /// The color a plan's tint draws in.
        public func color(for tint: StatusIndicatorPlan.Tint) -> CGColor {
            switch tint {
            case .loading: loading
            case .attention: attention
            case .danger: danger
            case .success: success
            case .accent: accent ?? loading
            case .spinner: spinner ?? (accent ?? loading).copy(alpha: (accent ?? loading).alpha * 0.66) ?? loading
            case .unread: unread ?? Self.defaultUnread
            case .working: working ?? accent ?? loading
            }
        }
    }

    public private(set) var plan: StatusIndicatorPlan = .hidden
    public private(set) var config = StatusIndicatorConfig()
    public var colors: Colors? {
        didSet { if colors != oldValue { applyColors() } }
    }

    private(set) var glyphLayer: CAShapeLayer?
    /// The inputs the sublayers were last built from (``relayout()`` skips a build with the same).
    private var built: BuildInputs?
    /// Glyph builds, for tests.
    private(set) var glyphBuilds = 0
    private var trackLayer: CAShapeLayer?
    private(set) var nativeLayer: CALayer?
    /// The pixel side the native mask was rendered for.
    private var nativeSide: CGFloat = 0
    /// Braille spinner frames (masks) for the current size and font.
    private var brailleLayer: CALayer?
    private var brailleFrames: [CGImage] = []
    /// The working dots: a replicator of one dot (`StatusIndicatorLayer+Dots`).
    var dotsLayer: CAReplicatorLayer?
    var dotsGeometryKey: StatusDotsGeometryKey?
    /// A status icon set's mark: a tinted layer masked by `StatusMarkArt`
    /// (`StatusIndicatorLayer+Mark`), and what its mask was drawn for.
    var markLayer: CALayer?
    var markKey: StatusMarkKey?
    /// Centered unread dot drawn inside the spinner ring (`StatusIndicatorLayer+UnreadOverlay`).
    var centerDotLayer: CAShapeLayer?
    var centerDotGeometryKey: StatusCenterDotGeometryKey?
    /// Optional unread cue combined onto an active spinner (`StatusIndicatorLayer+UnreadOverlay`).
    public var unreadOverlay: StatusIndicatorUnreadOverlay = .none {
        didSet {
            guard unreadOverlay != oldValue else { return }
            if unreadOverlay == .centerDot || oldValue == .centerDot { if plan.glyph != .none { rebuild() } else { removeCenterDot() } }
            applyColors()
        }
    }

    /// The time base every loop counts its phase from (``SpinnerClock``); tests pass fixed times.
    public let clock: SpinnerClock

    /// - Parameter clock: The shared phase clock; the default reads the system clocks.
    public init(clock: SpinnerClock = SpinnerClock()) {
        self.clock = clock
        layer.actions = Self.noActions
        layer.isHidden = true
    }

    /// Frame in the host's layer coordinates; relays out the glyph.
    public var frame: CGRect {
        get { layer.frame }
        set {
            guard newValue != layer.frame else { return }
            layer.frame = newValue
            relayout()
        }
    }

    /// Backing scale of the host's window.
    public var contentsScale: CGFloat = 2 {
        didSet { if contentsScale != oldValue { relayout() } }
    }

    /// Whether the host's coordinate space is flipped (top-left origin).
    /// Nil asks Core Animation (`contentsAreFlipped` of the superlayer),
    /// which is right for plain layer trees like the tab strip; a view host
    /// passes its own `isFlipped`, because AppKit's backing layers report
    /// the flip of their ancestors.
    public var hostIsFlipped: Bool? {
        didSet { if hostIsFlipped != oldValue { relayout() } }
    }

    /// Bounds of `layer`.
    var bounds: CGRect { layer.bounds }
    static let noActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "contents": NSNull(), "opacity": NSNull(), "hidden": NSNull(),
        "path": NSNull(), "strokeColor": NSNull(), "fillColor": NSNull(), "backgroundColor": NSNull(),
        "strokeEnd": NSNull(), "lineWidth": NSNull(), "sublayers": NSNull(), "transform": NSNull(), "mask": NSNull(),
    ]

    /// The animation running now (tests, diagnostics).
    public var runningAnimation: StatusIndicatorPlan.Animation? {
        for (sublayer, key) in [(glyphLayer as CALayer?, "spin"), (markLayer, "spin"), (nativeLayer, "step"), (glyphLayer, "pulse"), (markLayer, "pulse"), (glyphLayer, "breathe"), (markLayer, "breathe"), (brailleLayer?.mask, "frames"), (dotsLayer?.sublayers?.first, "wave")] {
            if let sublayer, sublayer.animation(forKey: key) != nil {
                return StatusIndicatorPlan.Animation(key: key)
            }
        }
        return nil
    }

    /// Show `plan` with `config`. Cheap when nothing changed; even then a loop the plan wants but
    /// the layer lacks (refused while loops were off, or lost) starts again, so a host that applies
    /// again repairs a still spinner (Leo 2026-10-20: rows whose spinners had stopped for a while).
    public func apply(_ plan: StatusIndicatorPlan, config: StatusIndicatorConfig) {
        guard plan != self.plan || config != self.config else {
            updateAnimation()
            return
        }
        let configChanged = config != self.config
        let glyphChanged = plan.glyph != self.plan.glyph || configChanged
        self.plan = plan
        self.config = config
        layer.isHidden = plan.glyph == .none
        if glyphChanged {
            // A settle still playing belongs to the glyph it was for, also when neither glyph loops.
            removeSettle()
            rebuild()
        }
        applyColors()
        // New loop timing or pulse depth: restart the running animation.
        if configChanged { removeAllAnimations() }
        updateAnimation()
    }

    /// Rebuilds the glyph for the current frame and scale. Hosts call it
    /// after they add `layer` to a (possibly flipped) tree.
    public func relayout() {
        // Sublayers draw in unflipped (bottom-left) space whatever the host
        // uses, so the arc, the check and the rotation direction are the
        // same in the flipped tab strip and in plain views.
        let flipped = hostIsFlipped ?? layer.superlayer?.contentsAreFlipped() ?? false
        if layer.isGeometryFlipped != flipped { layer.isGeometryFlipped = flipped }
        // A host lays out after every apply (a sidebar row's status flip); at the frame, scale and
        // flip the glyph was built for, building it again only drew the same shape again.
        if built != buildInputs { rebuild(); applyColors() }
        updateAnimation()
    }

    /// What ``rebuild()`` builds from: the glyph and config, the square it fills and the space it
    /// draws in. Equal inputs build the same sublayers.
    private struct BuildInputs: Equatable {
        var glyph: StatusIndicatorPlan.Glyph
        var config: StatusIndicatorConfig
        var rect: CGRect
        var scale: CGFloat
        var flipped: Bool
        var unreadOverlay: StatusIndicatorUnreadOverlay
    }

    private var buildInputs: BuildInputs {
        BuildInputs(glyph: plan.glyph, config: config, rect: glyphRect, scale: contentsScale, flipped: layer.isGeometryFlipped,
                    unreadOverlay: unreadOverlay)
    }

    // MARK: Geometry

    /// The diameter a dot glyph (the `.dot` glyph, or a mark drawing ``StaticStatusGlyph/dot``) paints,
    /// centered in the host whatever the host's size; nil paints it at its share of the host. A host
    /// whose dots share a column sets one diameter for them all (the sidebar's `statusDotSize`,
    /// Lawrence msg 19696: "dots are different size now which is very bad").
    public var dotDiameter: CGFloat? {
        didSet { if dotDiameter != oldValue, plan.glyph != .none { rebuild() } }
    }

    /// The share of its square the dot art fills (12 of the art's 20 units), measured once.
    private static let dotArtShare = StaticStatusGlyph.dot.path(in: CGRect(x: 0, y: 0, width: 1, height: 1)).boundingBoxOfPath.width

    /// The square the glyph fills: the host's bounds scaled by the setting, or, for a dot with a
    /// ``dotDiameter``, the square in which the dot paints that diameter.
    var glyphRect: CGRect {
        var side = min(bounds.width, bounds.height) * config.settings.scale
        if let dotDiameter {
            switch plan.glyph {
            case .dot where config.dotScale > 0: side = dotDiameter / CGFloat(config.dotScale)
            case .mark(.vector(.dot)) where Self.dotArtShare > 0: side = dotDiameter / Self.dotArtShare
            default: break
            }
        }
        return CGRect(x: bounds.midX - side / 2, y: bounds.midY - side / 2, width: side, height: side)
    }

    private func rebuild() {
        built = buildInputs
        glyphBuilds &+= 1
        let rect = glyphRect
        let thickness = config.settings.thickness
        if case .mark = plan.glyph {} else { removeMark() }
        switch plan.glyph {
        case .none:
            removeGlyph(); removeTrack(); removeNative(); removeBraille(); removeDots()
        case .arc:
            removeTrack(); removeNative(); removeBraille(); removeDots()
            let shape = makeGlyph(frame: rect)
            shape.path = CGPath(ellipseIn: shape.bounds.insetBy(dx: thickness / 2, dy: thickness / 2), transform: nil)
            shape.fillColor = nil
            shape.lineWidth = thickness
            shape.strokeStart = 0
            shape.strokeEnd = config.arcLength
        case .ring(let progress):
            removeNative(); removeBraille(); removeDots()
            let track = makeTrack(frame: rect)
            track.path = StatusGlyphGeometry.ringPath(in: track.bounds, thickness: thickness)
            track.lineWidth = thickness
            track.opacity = Float(config.trackOpacity)
            let shape = makeGlyph(frame: rect)
            shape.path = StatusGlyphGeometry.ringPath(in: shape.bounds, thickness: thickness)
            shape.fillColor = nil
            shape.lineWidth = thickness
            shape.strokeStart = 0
            shape.strokeEnd = progress
        case .native:
            removeGlyph(); removeTrack(); removeBraille(); removeDots()
            let native = makeNative(frame: rect)
            let scale = contentsScale
            if nativeSide != rect.width * scale {
                nativeSide = rect.width * scale
                native.mask?.contents = NativeSpinnerImage.image(side: rect.width, scale: scale)
            }
        case .dot:
            removeTrack(); removeNative(); removeBraille(); removeDots()
            let shape = makeGlyph(frame: rect)
            let side = rect.width * config.dotScale
            shape.path = CGPath(ellipseIn: CGRect(x: (rect.width - side) / 2, y: (rect.height - side) / 2, width: side, height: side), transform: nil)
            shape.lineWidth = 0
            shape.strokeEnd = 1
        case .check:
            removeTrack(); removeNative(); removeBraille(); removeDots()
            let shape = makeGlyph(frame: rect)
            shape.path = StatusGlyphGeometry.checkPath(in: StatusGlyphGeometry.checkRect(in: shape.bounds))
            shape.fillColor = nil
            shape.lineWidth = max(thickness, 1.25)
            shape.lineJoin = .round
            shape.strokeStart = 0
            shape.strokeEnd = 1
        case .braille:
            removeGlyph(); removeTrack(); removeNative(); removeDots()
            let braille = makeBraille(frame: rect)
            let frames = BrailleSpinnerImage.images(side: rect.width, scale: contentsScale, family: config.terminalFontFamily)
            if frames != brailleFrames {
                brailleFrames = frames
                braille.mask?.removeAllAnimations()
                braille.mask?.contents = frames.first
            }
        case .dots:
            removeGlyph(); removeTrack(); removeNative(); removeBraille()
            buildDots(in: rect)
        case .bars:
            removeGlyph(); removeTrack(); removeNative(); removeBraille()
            buildDots(in: rect, bars: true)
        case .mark(let mark):
            removeGlyph(); removeTrack(); removeNative(); removeBraille(); removeDots()
            buildMark(mark, in: rect)
        }
        rebuildUnreadOverlay(in: rect)
    }

    // MARK: Sublayers

    private func makeGlyph(frame: CGRect) -> CAShapeLayer {
        let shape = glyphLayer ?? {
            let shape = CAShapeLayer()
            shape.actions = Self.noActions
            shape.lineCap = .round
            layer.addSublayer(shape)
            glyphLayer = shape
            return shape
        }()
        shape.contentsScale = contentsScale
        if shape.frame != frame { shape.frame = frame }
        return shape
    }

    private func makeTrack(frame: CGRect) -> CAShapeLayer {
        let track = trackLayer ?? {
            let track = CAShapeLayer()
            track.actions = Self.noActions
            track.fillColor = nil
            layer.insertSublayer(track, at: 0)
            trackLayer = track
            return track
        }()
        track.contentsScale = contentsScale
        if track.frame != frame { track.frame = frame }
        return track
    }

    private func makeNative(frame: CGRect) -> CALayer {
        let native = nativeLayer ?? {
            let native = CALayer()
            native.actions = Self.noActions
            let mask = CALayer()
            mask.actions = Self.noActions
            mask.contentsGravity = .resizeAspect
            native.mask = mask
            layer.addSublayer(native)
            nativeLayer = native
            return native
        }()
        if native.frame != frame {
            native.frame = frame
            native.mask?.frame = native.bounds
        }
        native.mask?.contentsScale = contentsScale
        return native
    }

    private func makeBraille(frame: CGRect) -> CALayer {
        let braille = brailleLayer ?? {
            let braille = CALayer()
            braille.actions = Self.noActions
            let mask = CALayer()
            mask.actions = Self.noActions
            mask.contentsGravity = .resizeAspect
            braille.mask = mask
            layer.addSublayer(braille)
            brailleLayer = braille
            return braille
        }()
        if braille.frame != frame {
            braille.frame = frame
            braille.mask?.frame = braille.bounds
        }
        braille.mask?.contentsScale = contentsScale
        return braille
    }

    private func removeGlyph() { glyphLayer?.removeFromSuperlayer(); glyphLayer = nil }
    private func removeTrack() { trackLayer?.removeFromSuperlayer(); trackLayer = nil }
    private func removeNative() { nativeLayer?.removeFromSuperlayer(); nativeLayer = nil; nativeSide = 0 }
    private func removeBraille() { brailleLayer?.removeFromSuperlayer(); brailleLayer = nil; brailleFrames = [] }

    private func removeAllAnimations() {
        // A settle still playing (StatusIndicatorLayer+Settle) must not scale the glyph that replaces it.
        removeSettle()
        glyphLayer?.removeAllAnimations()
        markLayer?.removeAllAnimations()
        nativeLayer?.removeAllAnimations()
        brailleLayer?.mask?.removeAllAnimations()
        dotsLayer?.sublayers?.first?.removeAllAnimations()
    }

    // MARK: Color and motion

    private func applyColors() {
        guard let colors else { return }
        let color = resolvedGlyphColor(in: colors)
        markLayer?.backgroundColor = color
        switch plan.glyph {
        case .dot:
            glyphLayer?.fillColor = color
            glyphLayer?.strokeColor = nil
        default:
            glyphLayer?.strokeColor = color
            glyphLayer?.fillColor = nil
        }
        trackLayer?.strokeColor = color
        nativeLayer?.backgroundColor = color
        brailleLayer?.backgroundColor = color
        (dotsLayer?.sublayers?.first as? CAShapeLayer)?.fillColor = color
        applyUnreadOverlayColor(colors)
    }

    private func updateAnimation() {
        let wanted = plan.animation
        guard wanted != runningAnimation else { return }
        removeAllAnimations()
        guard let wanted, let target = animationTarget(for: wanted) else { return }
        let animation: CAAnimation? = switch wanted {
        case .spin: Motion.indicators.spinAnimation()
        case .step: Motion.indicators.stepAnimation(steps: config.nativeSteps)
        case .pulse: pulseAnimation()
        case .frames: Motion.indicators.framesAnimation(brailleFrames)
        case .wave: waveAnimation()
        case .breathe: Motion.indicators.breathAnimation(low: Float(config.breathLow))
        }
        guard let animation else { return }
        // Every indicator loop runs on one clock (Lawrence 2026-10-14: "all spinners need to be
        // synced", cx-qtgj2; 2026-10-20 "synced and spinning in the same direction"): its phase
        // is Unix time mod its cycle (`SpinnerClock`), so a spinner that shows later, or resumes
        // after its window was hidden, joins in step with the rest (sidebar rows, tabs, hover
        // cards, chrome spinners) and with the web pages' spinners, which read the same clock.
        let cycle = animation.duration * (animation.autoreverses ? 2 : 1)
        animation.beginTime = target.convertTime(clock.beginTime(cycle: cycle), from: nil)
        target.add(animation, forKey: wanted.key)
    }

    private func animationTarget(for animation: StatusIndicatorPlan.Animation?) -> CALayer? {
        switch animation {
        case .step?: nativeLayer
        case .frames?: brailleLayer?.mask
        case .spin?, .pulse?, .breathe?: markLayer ?? glyphLayer
        case .wave?: dotsLayer?.sublayers?.first
        case nil: nil
        }
    }
}
