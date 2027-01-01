import AppKit
import CmuxNextCompat
import CmuxNextDesign
import Observation

/// Shows where a dragged tab will land. The drawing is one of the
/// `DropOverlayStyle`s (Debug Settings `drop.overlay.style`; default the
/// border-only outline, which animates itself on the compositor), switched
/// live even mid-drag. This view
/// covers the overlay plane and owns the motion: the target and its region
/// follow springs (Motion token from the tunable, `settle` for morph), so
/// every style moves the same way; Reduce Motion snaps (the layout passes
/// `animated: false`). Glass styles draw through `OverlaySurfaceView`, so
/// `OverlayMaterial.select` stays the one material choice.
final class DropHighlightView: NSView {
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

    private struct AppliedThemeKey: Equatable {
        let rendererID: ObjectIdentifier
        let style: DropOverlayStyle
        let material: OverlayMaterial
        let isDark: Bool
        let drawsLines: Bool
        let scale: CGFloat
        let accent: ColorKey
        let accentFill: ColorKey
        let danger: ColorKey
        let windowBackground: ColorKey
        let glassTint: ColorKey
        let textPrimary: ColorKey
        let onAccent: ColorKey
        let separator: ColorKey
    }

    private var renderer: any DropOverlayRenderer
    private var appliedThemeKey: AppliedThemeKey?
    var onApplyTheme: (@MainActor () -> Void)?
    private var targetSpring = AnimatedFrame(.zero, alpha: 0)
    private var regionSpring = AnimatedFrame(.zero)
    private var zone: DropOverlayZone = .center
    private var label = ""
    private var cornerRadius: CGFloat = 0
    /// The drop is refused (`label` is the reason) or keeps the tabs in
    /// place (`label` says so); set after `show` by the drag (tab-dnd).
    private var refused = false
    private var materialOverride: OverlayMaterial?
    private(set) var isShowing = false
    /// Called when a tunable change needs a redraw while nothing moves.
    var needsFrame: () -> Void = {}

    /// `material` pins one material (tests); nil follows this Mac.
    init(material: OverlayMaterial? = nil) {
        materialOverride = material
        renderer = DropOverlayRenderers.make(DropOverlayStyle.current, material: material)
        super.init(frame: .zero)
        wantsLayer = true
        install(renderer)
        isHidden = true
        alphaValue = 0
        setAccessibilityElement(false)
        observeTunables()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    nonisolated override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeIfNeeded()
    }

    func applyThemeIfNeeded(force: Bool = false) {
        let rendererID = ObjectIdentifier(renderer as AnyObject)
        let style = renderer.style
        let resolvedMaterial = material
        let isDark = themeTokens.isDark
        let drawsLines = Borders.drawsLines
        let scale = window?.backingScaleFactor ?? 2
        let key: AppliedThemeKey = performWithTheme {
            AppliedThemeKey(
                rendererID: rendererID,
                style: style,
                material: resolvedMaterial,
                isDark: isDark,
                drawsLines: drawsLines,
                scale: scale,
                accent: ColorKey(Palette.accent),
                accentFill: ColorKey(Palette.accentFill),
                danger: ColorKey(Palette.danger),
                windowBackground: ColorKey(Palette.windowBackground),
                glassTint: ColorKey(Palette.glassTint),
                textPrimary: ColorKey(Palette.textPrimary),
                onAccent: ColorKey(Palette.onAccent),
                separator: ColorKey(Palette.separator)
            )
        }
        guard force || appliedThemeKey != key else { return }
        appliedThemeKey = key
        renderer.applyTheme()
        onApplyTheme?()
    }

    // MARK: State for debug and tests

    var style: DropOverlayStyle { renderer.style }
    /// The material glass styles draw in (this Mac's when the style has no glass).
    var material: OverlayMaterial { renderer.material ?? materialOverride ?? OverlayMaterial.current }
    func pinMaterial(_ material: OverlayMaterial?) {
        materialOverride = material
        appliedThemeKey = nil
        renderer.pinMaterial(material)
    }
    /// The target rect as drawn now (this view's coordinates).
    var targetRect: CGRect { targetSpring.rect }
    /// The rect the target settles on (this view's coordinates), before any motion reaches it.
    var destinationRect: CGRect { targetSpring.targetRect }
    /// The shown target takes the classic fill (`DropOverlayFrame.fills`).
    private var fills = true
    /// The final frames of the panes the drop resizes (`DropOverlayFrame.companions`).
    private var companions: [CGRect] = []
    /// The outline style's renderer, when that style draws (tests, debug).
    var outline: OutlineRenderer? { renderer as? OutlineRenderer }

    // MARK: Showing

    /// Moves the overlay to `rect` inside `region` (superview coordinates).
    /// `pointer` is where the drag is (morph grows from it). Returns true
    /// if an animation frame is needed. Tokens and tunables are re-read on
    /// every call, so a change applies to the next pointer move.
    func show(_ rect: CGRect, region: CGRect, zone: DropOverlayZone, text: String, inset: CGFloat, cornerRadius: CGFloat,
              pointer: CGPoint, animated: Bool, fills: Bool = true, companions: [CGRect] = []) -> Bool {
        refreshStyle()
        self.fills = fills
        self.companions = companions
        let animated = animated && DropOverlayTunables.animated.value
        let target = rect.insetBy(dx: inset, dy: inset)
        self.zone = zone
        self.label = text
        self.cornerRadius = cornerRadius
        refused = false
        if !isShowing {
            let wasVisible = !isHidden && targetSpring.alpha.value > 0.001
            isShowing = true
            isHidden = false
            if !wasVisible {
                let start: CGRect
                if renderer.style == .morph {
                    start = DropOverlayGeometry.morphStart(pointer: pointer, width: CGFloat(DropOverlayTunables.morphStartWidth.value))
                } else {
                    let share = CGFloat(DropOverlayTunables.appearInset.value)
                    start = target.insetBy(dx: target.width * share, dy: target.height * share)
                }
                targetSpring = AnimatedFrame(start, alpha: animated ? 0 : 1)
                regionSpring = AnimatedFrame(region == target ? start : region)
            }
            // Theme changes and tunable changes re-apply colors on their own;
            // a new drag re-reads them once.
            applyThemeIfNeeded()
        }
        targetSpring.setTarget(target, alpha: 1)
        regionSpring.setTarget(region)
        // A self-driven style animates on the compositor: no frame clock.
        if !animated || renderer.drivesOwnMotion {
            targetSpring.snap()
            regionSpring.snap()
        }
        apply(animated: animated)
        return animated && !renderer.drivesOwnMotion
    }

    /// Replaces the label of the target on show: the reason a drop there
    /// is refused, or that it keeps the tabs in place. Nil restores nothing
    /// (the next `show` sets the target's own label).
    func setNote(_ text: String?, refused: Bool) {
        guard isShowing, let text else { return }
        guard text != label || refused != self.refused else { return }
        label = text
        self.refused = refused
        apply()
    }

    var isRefused: Bool { refused }
    var labelText: String { label }

    func hide(animated: Bool) -> Bool {
        guard isShowing else {
            // A drop or cancel while a refused target's ring still fades out: it goes at once (classic).
            if !animated, renderer.drivesOwnMotion { renderer.hide(animated: false) }
            return false
        }
        if renderer.drivesOwnMotion {
            isShowing = false
            refused = false
            renderer.hide(animated: animated && DropOverlayTunables.animated.value)
            return false
        }
        isShowing = false
        targetSpring.alpha.target = 0
        if !animated || !DropOverlayTunables.animated.value {
            targetSpring.snap()
            regionSpring.snap()
            apply()
            return false
        }
        return true
    }

    /// Lands the overlay's springs at their targets now (the window went out of sight).
    func settle() {
        targetSpring.snap()
        regionSpring.snap()
        apply()
    }

    func step(_ dt: Double) -> Bool {
        let token: MotionSpring = renderer.style == .morph ? .settle : DropOverlayTunables.spring.value
        let parameters = Motion.panes.spring(token)
        let alphaParameters = Motion.panes.spring(.track)
        let a = targetSpring.advance(dt, parameters: parameters, alphaParameters: alphaParameters)
        let b = regionSpring.advance(dt, parameters: parameters)
        apply()
        return a || b
    }

    // MARK: Private

    private func apply(animated: Bool = false) {
        if let superview, frame != superview.bounds { frame = superview.bounds }
        // A self-driven style (the outline ring) fades itself out on hide.
        // Updating it after that would show its last target again: the
        // layout's frames after a drop (the new split animating) brought
        // the ring back, and it stayed (cx-ohle, cx-x7pl).
        if isShowing || !renderer.drivesOwnMotion {
            renderer.update(DropOverlayFrame(target: targetSpring.rect, finalTarget: targetSpring.targetRect, region: regionSpring.rect,
                                             zone: zone, bounds: bounds,
                                             cornerRadius: cornerRadius, label: label, showsLabel: DropOverlayTunables.showLabel.value,
                                             refused: refused, animated: animated, fills: fills,
                                             companions: isShowing ? companions : []))
        }
        alphaValue = targetSpring.alpha.value * CGFloat(DropOverlayTunables.opacity.value)
        if !isShowing && targetSpring.alpha.value <= 0.001 { isHidden = true }
    }

    private func install(_ renderer: any DropOverlayRenderer) {
        renderer.view.frame = bounds
        renderer.view.autoresizingMask = [.width, .height]
        addSubview(renderer.view)
        applyThemeIfNeeded(force: true)
    }

    /// Swaps the renderer when the style tunable changed.
    private func refreshStyle() {
        let style = DropOverlayStyle.current
        guard style != renderer.style else { return }
        renderer.view.removeFromSuperview()
        renderer = DropOverlayRenderers.make(style, material: materialOverride)
        install(renderer)
    }

    private var tracking: CancellableTracking.Held? // the armed tracking below; ends with the view
    /// Redraws on any drop overlay tunable change (style switches live
    /// mid-drag, or while `debug.drop_highlight` holds the overlay still).
    /// One-shot Observation, re-armed after each change; no polling.
    private func observeTunables() {
        tracking = CancellableTracking.track {
            _ = DropOverlayStyle.current
            for descriptor in DropOverlayTunables.all { _ = TunableStore.shared.override(descriptor.key) }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshStyle()
                if self.isShowing || !self.isHidden {
                    self.applyThemeIfNeeded(force: true)
                    self.apply()
                    self.needsFrame()
                }
                self.observeTunables()
            }
        }.registration.held
    }
}
