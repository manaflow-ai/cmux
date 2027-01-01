public import AppKit
import QuartzCore
public import CmuxNextDesignTokens

/// The hover, pressed, selected and keyboard-focus look shared by chrome
/// controls (sidebar rows and buttons, tab strip buttons, onboarding rows):
/// a theme-token fill one tonal step per state (`hoverFill`, then
/// `selectionFill`, then `pressedFill`; a hover over a resting fill takes
/// `raisedHoverFill`) and a `focusRing` outline, faded as
/// `fade(to:pressed:)` says. The fill is its own sublayer, drawn
/// `outset` beyond the view's bounds, so nothing moves or resizes when it
/// shows (plans/cmux-next/motion.md). A view that draws its own content
/// (a button's title) uses its backing layer's background instead, which
/// sits under that content.
@MainActor
public final class ChromeHover {
    public struct State: Equatable {
        public var hovering: Bool
        public var pressed: Bool
        public var focused: Bool
        /// The control is the current one (an active item); hover adds nothing.
        public var selected: Bool
        /// The control opened something that is still open (a toggle that is on): it keeps the hover
        /// fill wherever the pointer is, also in calm mode, which paints no pointer hover.
        public var lit: Bool

        public init(hovering: Bool = false, pressed: Bool = false, focused: Bool = false, selected: Bool = false, lit: Bool = false) {
            self.hovering = hovering
            self.pressed = pressed
            self.focused = focused
            self.selected = selected
            self.lit = lit
        }
    }

    private struct ColorKey: Equatable {
        let r, g, b, a: CGFloat
        init(_ color: NSColor) {
            let resolved = color.usingColorSpace(.sRGB) ?? color
            r = resolved.redComponent; g = resolved.greenComponent; b = resolved.blueComponent; a = resolved.alphaComponent
        }
    }

    private struct AppliedRefreshKey: Equatable {
        let paintsFill: Bool
        let fill: ColorKey?
        let borderWidth: CGFloat
        let border: ColorKey?
        let pressed: Bool
    }

    private static let noGeometryActions: [String: any CAAction] = ["bounds": NSNull(), "position": NSNull()]

    private weak var view: NSView?
    private let fill: CALayer
    private let outset: NSSize
    private let trackingOptions: NSTrackingArea.Options
    private var tracking: NSTrackingArea?
    private var appliedRefreshKey: AppliedRefreshKey?
    private var appliedFillCGColor: CGColor?
    var onRefreshApplied: (@MainActor () -> Void)?
    /// The pointer hover that sets `state.hovering` (`followPointer`).
    public private(set) var pointer: PointerHover?
    public var state = State() {
        didSet { if state != oldValue { refresh() } }
    }
    /// Off: no fill in any state (``ChromeHoverStyle/glyph``); the view's glyph ink carries hover and press. The
    /// keyboard focus ring still draws.
    public var paintsFill = true {
        didSet { if paintsFill != oldValue { refresh(animated: false) } }
    }

    /// - Parameter tracking: `.activeAlways` for window chrome (hover shows
    ///   in a background window, as in the sidebar), `.activeInKeyWindow`
    ///   for sheets and onboarding.
    public init(_ view: NSView, outset: NSSize = .zero, cornerRadius: CGFloat = Metrics.itemCornerRadius, behindContent: Bool = false,
                tracking: NSTrackingArea.Options = .activeAlways) {
        self.view = view
        self.outset = behindContent ? .zero : outset
        trackingOptions = tracking
        view.wantsLayer = true
        view.layer?.masksToBounds = false
        fill = behindContent ? (view.layer ?? CALayer()) : CALayer()
        fill.cornerRadius = cornerRadius
        fill.cornerCurve = .continuous
        guard !behindContent else { return }
        fill.actions = Self.noGeometryActions
        view.layer?.insertSublayer(fill, at: 0)
    }

    /// The fill's corner: a control nested in a rounded container sets the container's concentric child corner
    /// (``ConcentricContainer/childRadius``) here.
    public var cornerRadius: CGFloat {
        get { fill.cornerRadius }
        set { fill.cornerRadius = newValue }
    }

    /// Whether the fill is the view's own backing layer (under its content).
    public var drawsBehindContent: Bool { fill === view?.layer }

    /// The fill's color for a state, from theme tokens; `rest` when idle
    /// (a tile's faint fill), nil for no fill. Pressed wins over selected,
    /// selected over hovered. Focus is an outline, never a fill. A hover over a
    /// resting fill takes `raisedHoverFill`, so it still shows a change.
    public static func fillColor(_ state: State, rest: NSColor? = nil) -> NSColor? {
        if state.pressed { return Palette.pressedFill }
        if state.selected { return Palette.selectionFill }
        if state.lit {
            // A look's `appearance.metrics.toolbarButtonActiveFill`: the text color at that share (Claude's 14%).
            if let share = DesignSettings.shared.overrides[.toolbarButtonActiveFill] { return Palette.textPrimary.withAlphaComponent(share) }
            return rest == nil ? Palette.hoverFill : raisedHoverFill
        }
        // Calm mode (`ui.calm`): the pointer paints no hover fill.
        guard state.hovering, DesignSettings.shared.showsHoverFills else { return rest }
        return rest == nil ? Palette.hoverFill : raisedHoverFill
    }

    /// The hover over a control that already rests on `Palette.hoverFill` (a sidebar tile, a quiet
    /// button): the same neutral ink midway between the hover and the pressed fill (0.10 dark, 0.08
    /// light, what a theme without an accent always showed here), so a press still reads past it.
    /// Never the selection fill, which is the theme's accent (Leo 2026-10-20: a hover is not a
    /// selection, and sidebar hovers paint no theme color). Call inside the view's theme scope.
    public static var raisedHoverFill: NSColor {
        let hover = Palette.hoverFill
        return hover.withAlphaComponent((hover.alphaComponent + Palette.pressedFill.alphaComponent) / 2)
    }

    /// How a hover or pressed fill reaches `color`, as Edge draws it
    /// (cx-f6i7): nil (at once) for a press, so a quick click always shows;
    /// `hoverOut` as the fill clears (instant by default, so a fast sweep
    /// leaves no trail); `hover`, a fast ease, as it shows or eases back from
    /// a press.
    static func fade(to color: CGColor?, pressed: Bool = false) -> MotionFade? {
        fade(showing: (color?.alpha ?? 0) > 0, pressed: pressed)
    }

    /// `fade(to:pressed:)` for a view that sets its fill inside
    /// `Motion.transaction`: whether the new fill shows at all.
    public static func fade(showing: Bool, pressed: Bool = false) -> MotionFade? {
        pressed ? nil : showing ? .hover : .hoverOut
    }

    /// Sets `layer`'s fill to `color` (nil clears it), fading as
    /// `fade(to:pressed:)` says when `animated`, at once otherwise. For views
    /// that keep their own fill layer (a pill inset in a row). `clearing`
    /// replaces `hoverOut` as the fill clears (sidebar rows fade out too).
    /// Call inside the view's theme scope.
    public static func paint(_ layer: CALayer, _ color: NSColor?, animated: Bool, pressed: Bool = false,
                             clearing: MotionFade = .hoverOut) {
        let target = color?.cgColor
        // A faded-out fill keeps an alpha-0 model value: already clear.
        let shown = color == nil && layer.backgroundColor?.alpha == 0 ? nil : layer.backgroundColor
        guard shown != target else { return }
        guard animated, let token = fade(to: target, pressed: pressed).map({ $0 == .hoverOut ? clearing : $0 }) else {
            layer.removeAnimation(forKey: "backgroundColor")
            Motion.feedback.transaction(nil) { layer.backgroundColor = target }
            return
        }
        // Fade to or from the same color at alpha 0, not to black (a `.clear`
        // rest color is black at alpha 0), starting from what is on screen so
        // a reversal mid-fade never jumps.
        let onScreen = layer.presentation()?.backgroundColor ?? layer.backgroundColor
        let hue: CGColor?
        if let target, target.alpha > 0 { hue = target }
        else if let onScreen, onScreen.alpha > 0 { hue = onScreen }
        else if let current = layer.backgroundColor, current.alpha > 0 { hue = current }
        else { hue = nil }
        let clear = hue?.copy(alpha: 0) ?? NSColor.clear.cgColor
        let end = target.flatMap { $0.alpha > 0 ? $0 : nil } ?? clear
        let start = onScreen.flatMap { $0.alpha > 0 ? $0 : nil } ?? clear
        Motion.feedback.set(layer, "backgroundColor", to: end, fade: token, from: start)
    }

    /// Call from the view's `layout()`.
    public func layout() {
        guard let view, !drawsBehindContent else { return }
        let targetFrame = view.bounds.insetBy(dx: -outset.width, dy: -outset.height)
        if fill.frame != targetFrame { fill.frame = targetFrame }
    }

    /// `state.hovering` follows the pointer through the shared hover owner
    /// (`PointerHover`): enter and exit, and every geometry or visibility
    /// change (a hide or collapse under a still pointer clears it). The view
    /// sets no hover itself and needs no `updateTrackingAreas` call.
    /// `isHoverable` gates it (a disabled control); `onChange` runs after
    /// the state changes (the view's own colors).
    public func followPointer(isHoverable: @escaping () -> Bool = { true }, onChange: (() -> Void)? = nil) {
        guard let view, pointer == nil else { return }
        if let tracking { view.removeTrackingArea(tracking) }
        tracking = nil
        let pointer = PointerHover(view, requiresKeyWindow: trackingOptions.contains(.activeInKeyWindow))
        pointer.isHoverable = isHoverable
        pointer.onChange = { [weak self] hovering in
            guard let self else { return }
            self.state.hovering = hovering
            onChange?()
        }
        self.pointer = pointer
        pointer.refresh()
    }

    /// Call from the view's `updateTrackingAreas()` (not needed after
    /// `followPointer`).
    public func updateTrackingAreas() {
        guard let view, pointer == nil else { return }
        view.keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, trackingOptions])
    }

    /// Applies the state's colors, fading the fill when `animated`; pass
    /// false to re-resolve them at once (theme or appearance change).
    public func refresh(animated: Bool = true) {
        guard let view else { return }
        view.performWithTheme {
            let targetFill = paintsFill ? Self.fillColor(state) : nil
            let targetBorderWidth = state.focused ? Metrics.lineWidth(1.5) : 0
            let targetBorderNSColor: NSColor? = targetBorderWidth > 0 ? Palette.focusRing : nil
            let key = AppliedRefreshKey(
                paintsFill: paintsFill,
                fill: targetFill.map(ColorKey.init),
                borderWidth: targetBorderWidth,
                border: targetBorderNSColor.map(ColorKey.init),
                pressed: state.pressed
            )
            let needsSnap = !animated && fill.animation(forKey: "backgroundColor") != nil
            let fillAligned = targetFill == nil
                ? (fill.backgroundColor == nil || fill.backgroundColor?.alpha == 0)
                : (fill.backgroundColor == appliedFillCGColor)
            guard appliedRefreshKey != key || needsSnap || !fillAligned || fill.borderWidth != targetBorderWidth else { return }
            appliedRefreshKey = key
            // `paint` eases from the color at alpha 0, so the first hover fades in too.
            Self.paint(fill, targetFill, animated: animated, pressed: state.pressed)
            appliedFillCGColor = fill.backgroundColor
            let targetBorderColor = targetBorderNSColor?.cgColor
            if fill.borderWidth != targetBorderWidth || (targetBorderWidth > 0 && fill.borderColor != targetBorderColor) {
                Motion.feedback.transaction(nil) {
                    if let targetBorderColor { fill.borderColor = targetBorderColor }
                    fill.borderWidth = targetBorderWidth
                }
            }
            onRefreshApplied?()
        }
    }
}

public extension NSView {
    /// Keeps one `.inVisibleRect` tracking area owned by `self` across `updateTrackingAreas()` passes.
    /// AppKit tracks the view's visible rect automatically when `.inVisibleRect` is set, so replacing
    /// the area on every scroll or layout pass only causes redundant tracking-rect invalidations.
    @discardableResult
    func keepVisibleRectTrackingArea(_ current: inout NSTrackingArea?, options: NSTrackingArea.Options) -> NSTrackingArea {
        let required = options.union(.inVisibleRect)
        if let existing = current, existing.options == required, existing.owner === self,
           trackingAreas.contains(where: { $0 === existing }) {
            return existing
        }
        if let existing = current { removeTrackingArea(existing) }
        let area = NSTrackingArea(rect: .zero, options: required, owner: self, userInfo: nil)
        addTrackingArea(area)
        current = area
        return area
    }
}
