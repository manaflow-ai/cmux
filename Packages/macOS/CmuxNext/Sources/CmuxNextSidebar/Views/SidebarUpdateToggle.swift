import AppKit
import CmuxNextDesign
import CmuxNextIcons
import QuartzCore

/// The update card's Automatic Updates control, drawn in theme colors (a
/// system checkbox or switch would draw the system accent). It shows the
/// setting and a click asks to change it; the control follows when the
/// setting changes. By default a compact switch at the card's text edge with
/// the label after it (``SidebarUpdateToggleLook``, Leo 2026-10-20: the filled
/// box read as an unstyled native checkbox; 2026-10-22: "he preferred the
/// checkbox on the left"); Debug Settings brings the checkbox back. The switch's centre sits on the
/// label's cap-height midline, and the knob slides and the track fills on
/// the sidebar's motion gate (Leo 2026-10-22: "a toggle is nicer than a
/// checkbox, just make it look better").
final class SidebarUpdateToggle: NSView {
    struct ConfigKey: Equatable {
        let title: String
        let isOn: Bool
        let look: SidebarUpdateToggleLook
    }

    struct LayoutKey: Equatable {
        let bounds: CGRect
        let look: SidebarUpdateToggleLook
        let isOn: Bool
        let boxSize: CGFloat
        let font: NSFont
        let title: String
        let scale: CGFloat
        let space2: CGFloat
        let cornerRadius: CGFloat
    }

    struct PaintKey: Equatable {
        let look: SidebarUpdateToggleLook
        let isOn: Bool
        let showsKeyFocus: Bool
        let boxFill: CGColor
        let boxBorder: CGColor
        let boxBorderWidth: CGFloat
        let knobFill: CGColor?
        let knobShadow: CGColor?
        let markTint: CGColor?
        let labelInk: CGColor
    }

    var onToggle: ((Bool) -> Void)?
    private(set) var isOn = false
    /// The checkbox's box, or the switch's track (the first sublayer either way: it carries the focus ring).
    private let box = CALayer()
    /// The switch's knob (hidden for the checkbox).
    private let knob = CALayer()
    private var knobShadowSize: CGSize?
    private struct LabelHeightKey: Equatable {
        let text: String
        let font: NSFont
    }
    private var cachedLabelHeight: (key: LabelHeightKey, height: CGFloat)?
    private var cachedMarkSide: CGFloat?
    private(set) var appliedConfigKey: ConfigKey?
    private(set) var appliedLayoutKey: LayoutKey?
    private(set) var appliedPaintKey: PaintKey?
    let mark = DecorativeImageView() // the checkbox's AXValue says it
    /// The label (internal for the alignment test).
    let label = ChromeLabel(labelWithString: "")
    /// The look this control draws (tests set it; nil follows `sidebar.updateCard.automaticControl`).
    var fixedLook: SidebarUpdateToggleLook? { didSet { if fixedLook != oldValue { needsLayout = true; needsDisplay = true } } }
    var look: SidebarUpdateToggleLook { fixedLook ?? SidebarTunables.updateCardAutomaticControl.value }

    /// Full Keyboard Access focus: the box's edge in the theme's focus color, not the system's blue ring.
    private var isKeyFocused = false { didSet { if isKeyFocused != oldValue { needsDisplay = true } } }
    private var showsKeyFocus: Bool { KeyWindowRepaint.showsFocus(self, focused: isKeyFocused) }
    private lazy var keyRepaint = KeyWindowRepaint(self)

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        focusRingType = .none
        box.cornerCurve = .continuous
        box.borderWidth = 1
        box.actions = ["borderColor": NSNull(), "borderWidth": NSNull()]
        layer?.addSublayer(box)
        // The knob and track change only through `slideSwitch()`'s motion transaction (or with actions
        // disabled in layout and updateLayer), so the motion switches and Reduce Motion snap them.
        knob.actions = ["hidden": NSNull()]
        layer?.addSublayer(knob)
        mark.imageScaling = .scaleProportionallyDown
        label.lineBreakMode = .byTruncatingTail
        label.maximumNumberOfLines = 1
        [mark, label].forEach(addSubview)
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    nonisolated override var isFlipped: Bool { true }
    nonisolated override var wantsUpdateLayer: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The size Debug Settings picks (`sidebar.updateCard.automaticSize`): Regular by default.
    static var size: SidebarUpdateToggleSize { SidebarTunables.updateCardAutomaticSize.value }
    static var font: NSFont {
        switch size {
        case .compact: Typography.cardCaption
        case .regular: Typography.cardBody
        case .large: Typography.cardMessage
        }
    }
    static var boxSize: CGFloat {
        switch size {
        case .compact: Metrics.smallIconSize - Metrics.space1
        case .regular: Metrics.smallIconSize
        case .large: Metrics.smallIconSize + Metrics.space1
        }
    }
    /// The switch's track: as tall as the checkbox's box, a little under twice as wide.
    static var switchSize: CGSize { CGSize(width: ceil(boxSize * 1.75), height: boxSize) }
    static var height: CGFloat { max(boxSize, ceil(font.boundingRectForFont.height)) }

    /// - Parameter animated: Whether a change of `isOn` may slide (the card passes false while it
    ///   is not already showing); it still slides only when ``canSlide``.
    func configure(title: String, isOn: Bool, animated: Bool = true) {
        let currentLook = look
        let configKey = ConfigKey(title: title, isOn: isOn, look: currentLook)
        guard appliedConfigKey != configKey else { return }
        let titleChanged = label.stringValue != title
        if titleChanged { label.stringValue = title }
        let changed = isOn != self.isOn
        self.isOn = isOn
        // Only a switch already on screen slides: the card's first configure (isOn starts false,
        // the track has no frame yet) or a hidden card puts the knob in place with no motion.
        if changed, animated, canSlide { slideSwitch() }
        if titleChanged || appliedConfigKey == nil { setAccessibilityLabel(title) }
        if changed || appliedConfigKey == nil { setAccessibilityValue(isOn ? 1 : 0) }
        if appliedConfigKey?.look != currentLook { setAccessibilitySubrole(currentLook == .switchControl ? .switch : nil) }
        appliedConfigKey = configKey
        needsLayout = true
        needsDisplay = true
    }

    /// The label as drawn.
    var title: String { label.stringValue }

    /// The switch has a laid-out track (set by `layout()`'s switch case).
    private(set) var hasLaidOutSwitch = false
    /// A state change animates: the switch has been laid out and is visible in a window. Before
    /// its first layout the track has no frame, so a slide would start from the row's corner.
    var canSlide: Bool { look == .switchControl && hasLaidOutSwitch && window != nil && !isHiddenOrHasHiddenAncestor }

    /// The switch follows a new state: the knob slides and the track fills on the sidebar's
    /// selection spring (`Motion.sidebar`); with animation off it lands in one frame. Layout and
    /// `updateLayer` set the same values with actions disabled, which leaves the slide running.
    private func slideSwitch() {
        Motion.sidebar.transaction(spring: .selection, in: window) {
            knob.frame = Self.knobFrame(in: box.frame, isOn: isOn)
            performWithTheme {
                let colors = Self.switchColors(isOn: isOn)
                box.backgroundColor = colors.track.cgColor
                if !showsKeyFocus { box.borderColor = colors.edge.cgColor }
                knob.backgroundColor = colors.knob.cgColor
            }
        }
    }

    /// Where the switch's centre goes in a row whose label sits at `labelTop`: the label's
    /// cap-height midline (its first baseline less half the cap height), so the switch and the
    /// label's letters share one centre line rather than two boxes' centres.
    static func switchMidY(labelTop: CGFloat, baseline: CGFloat, font: NSFont) -> CGFloat {
        labelTop + baseline - font.capHeight / 2
    }

    override func layout() {
        super.layout()
        let side = Self.boxSize, b = bounds, font = Self.font, currentLook = look
        let scale = window?.backingScaleFactor ?? 0
        let space2 = Metrics.space2
        let cornerRadius = Metrics.controlCornerRadius
        let layoutKey = LayoutKey(bounds: b, look: currentLook, isOn: isOn, boxSize: side, font: font,
                                  title: label.stringValue, scale: scale, space2: space2, cornerRadius: cornerRadius)
        guard appliedLayoutKey != layoutKey else { return }
        if label.font != font { label.font = font }
        let heightKey = LabelHeightKey(text: label.stringValue, font: font)
        let th: CGFloat
        if let cached = cachedLabelHeight, cached.key == heightKey {
            th = cached.height
        } else {
            th = ceil(label.intrinsicContentSize.height)
            cachedLabelHeight = (heightKey, th)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        switch currentLook {
        case .switchControl:
            // The switch at the card's text edge, the label after it (the checkbox's place).
            let track = Self.switchSize
            let labelTop = (b.height - th) / 2
            let midY = Self.switchMidY(labelTop: labelTop, baseline: label.firstBaselineOffsetFromTop, font: font)
            let trackY = scale > 0 ? ((midY - track.height / 2) * scale).rounded() / scale
                : (midY - track.height / 2).rounded()
            let trackFrame = CGRect(x: 0, y: trackY, width: track.width, height: track.height)
            if box.frame != trackFrame { box.frame = trackFrame }
            hasLaidOutSwitch = !trackFrame.isEmpty
            let trackRadius = track.height / 2
            if box.cornerRadius != trackRadius { box.cornerRadius = trackRadius }
            let nextKnobFrame = Self.knobFrame(in: trackFrame, isOn: isOn)
            if knob.frame != nextKnobFrame { knob.frame = nextKnobFrame }
            let knobRadius = knob.frame.height / 2
            if knob.cornerRadius != knobRadius { knob.cornerRadius = knobRadius }
            if knob.bounds.isEmpty {
                if knob.shadowPath != nil { knob.shadowPath = nil }
                knobShadowSize = nil
            } else if knobShadowSize != knob.bounds.size || knob.shadowPath == nil {
                knobShadowSize = knob.bounds.size
                knob.shadowPath = CGPath(ellipseIn: knob.bounds, transform: nil)
            }
            if knob.isHidden { knob.isHidden = false }
            if !mark.isHidden { mark.isHidden = true }
            let x = trackFrame.maxX + space2
            let labelFrame = NSRect(x: x, y: labelTop, width: max(0, b.width - x), height: th)
            if label.frame != labelFrame { label.frame = labelFrame }
        case .checkbox:
            let boxFrame = CGRect(x: 0, y: (b.height - side) / 2, width: side, height: side)
            if box.frame != boxFrame { box.frame = boxFrame }
            if box.cornerRadius != cornerRadius { box.cornerRadius = cornerRadius }
            hasLaidOutSwitch = false
            if !knob.isHidden { knob.isHidden = true }
            if knob.shadowPath != nil { knob.shadowPath = nil }
            knobShadowSize = nil
            let inset = side * 0.18
            let markSide = side - 2 * inset
            if cachedMarkSide != markSide || mark.image == nil {
                mark.image = NSImage.icon(.stateSelected, size: markSide)
                cachedMarkSide = markSide
            }
            let markFrame = boxFrame.insetBy(dx: inset, dy: inset)
            if mark.frame != markFrame { mark.frame = markFrame }
            let x = boxFrame.maxX + space2
            let labelFrame = NSRect(x: x, y: (b.height - th) / 2, width: max(0, b.width - x), height: th)
            if label.frame != labelFrame { label.frame = labelFrame }
        }
        CATransaction.commit()
        appliedLayoutKey = layoutKey
    }

    /// The switch's knob in `track`: a circle inset by 2 pt, at the trailing end when on.
    static func knobFrame(in track: CGRect, isOn: Bool) -> CGRect {
        let inset: CGFloat = 2, side = max(0, track.height - 2 * inset)
        let x = isOn ? track.maxX - inset - side : track.minX + inset
        return CGRect(x: x, y: track.minY + inset, width: side, height: side)
    }

    /// The switch's track and knob colors (theme-scoped: call inside `performWithTheme`): the
    /// theme's accent pair when on, a quiet fill with a hairline and a muted knob when off.
    static func switchColors(isOn: Bool) -> (track: NSColor, knob: NSColor, edge: NSColor) {
        isOn ? (Palette.accentFill, Palette.onAccent, Palette.accentFill)
            : (Palette.hoverFill, Palette.textTertiary, Palette.separator)
    }

    override func updateLayer() {
        let currentLook = look
        let keyFocused = showsKeyFocus
        performWithTheme {
            let labelColor = Palette.textSecondary
            let labelInk = labelColor.cgColor
            let key: PaintKey
            let markTintColor: NSColor?
            switch currentLook {
            case .switchControl:
                let colors = Self.switchColors(isOn: isOn)
                key = PaintKey(
                    look: currentLook, isOn: isOn, showsKeyFocus: keyFocused,
                    boxFill: colors.track.cgColor,
                    boxBorder: (keyFocused ? Palette.focusRing : colors.edge).cgColor,
                    boxBorderWidth: keyFocused ? Metrics.lineWidth(1.5) : Metrics.lineWidth(1),
                    knobFill: colors.knob.cgColor, knobShadow: Palette.shadow.cgColor,
                    markTint: nil, labelInk: labelInk
                )
                markTintColor = nil
            case .checkbox:
                let tint = Palette.textOnPrimary
                key = PaintKey(
                    look: currentLook, isOn: isOn, showsKeyFocus: keyFocused,
                    boxFill: (isOn ? Palette.textPrimary : NSColor.clear).cgColor,
                    boxBorder: (keyFocused ? Palette.focusRing : isOn ? Palette.textPrimary : Palette.textTertiary).cgColor,
                    boxBorderWidth: keyFocused ? Metrics.lineWidth(1.5) : 1,
                    knobFill: nil, knobShadow: nil, markTint: tint.cgColor, labelInk: labelInk
                )
                markTintColor = tint
            }
            guard appliedPaintKey != key else { return }
            // Sublayers have no view delegate: without this every color here would take Core
            // Animation's default implicit fade, outside the motion gate.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            if box.backgroundColor != key.boxFill { box.backgroundColor = key.boxFill }
            if box.borderColor != key.boxBorder { box.borderColor = key.boxBorder }
            if box.borderWidth != key.boxBorderWidth { box.borderWidth = key.boxBorderWidth }
            switch currentLook {
            case .switchControl:
                if knob.backgroundColor != key.knobFill { knob.backgroundColor = key.knobFill }
                // A small lift so the knob reads as a part that slides (the tooltip's elevation).
                if knob.shadowColor != key.knobShadow { knob.shadowColor = key.knobShadow }
                let shadowOpacity = Float(PopupStyle.elevation1.alpha)
                if knob.shadowOpacity != shadowOpacity { knob.shadowOpacity = shadowOpacity }
                let shadowRadius = PopupStyle.elevation1.layerRadius
                if knob.shadowRadius != shadowRadius { knob.shadowRadius = shadowRadius }
                let shadowOffset = PopupStyle.elevation1.layerOffset(flipped: isFlipped)
                if knob.shadowOffset != shadowOffset { knob.shadowOffset = shadowOffset }
                if !mark.isHidden { mark.isHidden = true }
            case .checkbox:
                if let markTintColor, mark.contentTintColor != markTintColor { mark.contentTintColor = markTintColor }
                let hideMark = !isOn
                if mark.isHidden != hideMark { mark.isHidden = hideMark }
            }
            if label.textColor != labelColor { label.textColor = labelColor }
            CATransaction.commit()
            appliedPaintKey = key
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        needsLayout = true
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
        toggle()
    }

    /// A click: asks for the other state; the box changes when the setting does.
    func toggle() { onToggle?(!isOn) }

    override func accessibilityPerformPress() -> Bool {
        toggle()
        return true
    }

    override var acceptsFirstResponder: Bool { NSApp.isFullKeyboardAccessEnabled }
    override var canBecomeKeyView: Bool { acceptsFirstResponder && !isHiddenOrHasHiddenAncestor }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        keyRepaint.track()
    }

    override func becomeFirstResponder() -> Bool {
        isKeyFocused = true
        return true
    }

    override func resignFirstResponder() -> Bool {
        isKeyFocused = false
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard Self.isActivationKey(event) else { return super.keyDown(with: event) }
        toggle()
    }

    /// Space or Return without modifiers.
    static func isActivationKey(_ event: NSEvent) -> Bool {
        event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting(.function).isEmpty
            && [" ", "\r", "\u{3}"].contains(event.charactersIgnoringModifiers ?? "")
    }
}
