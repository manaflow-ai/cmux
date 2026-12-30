import AppKit
import CmuxNextDesign

/// The dimensions chip: the device glyph and "54×44" in the top-trailing corner of a terminal whose
/// grid another view's claim sets and does not fit this one (an iPhone showing a full-screen app,
/// another device, another window; plans/cmux-next/sync-ux/DESIGN.md 2.6). Aziz, 2026-12-04: "When
/// the iPhone is connected and causing the rendering on the Mac to be resized, we should show a chip
/// overlaying in the top right labelling the dimensions currently shown (clicking it should also
/// provide the same configuration abilities as clicking Tab > Connected Devices on iOS as well)."
///
/// The whole chip is one button: a click opens Connected Devices (the grid and why, every device
/// showing the terminal, Terminal Size When Shared, Take over), the same popover as the tab's
/// Connected Devices…. Its tooltip and accessibility label say the long form, "Sized for Maya's
/// iPhone · 54×44". Hidden while this view sets the grid or the grid fits it.
///
/// It is a Liquid Glass pill (Aziz, 2026-12-05: "this needs to be rounded and look better liquid glassy
/// pill", "should match cmux classic exactly"). Classic's own size chip (`TerminalSizeBoundsChipView`,
/// Sources/TerminalSizeBoundsOverlayView.swift:317 on main) is a flat box with 4 pt corners, so the pill
/// takes classic's glyph-and-label capsule over a terminal pane (`CopyConfirmationCapsule`,
/// Sources/TerminalCopyConfirmationView.swift:143): 10 pt side padding, 5 pt above and below, 5 pt
/// between glyph and digits, a 10 pt glyph, 11 pt digits; and classic's glass pill over a terminal
/// (`FileDropHintBadgeView`, Sources/FileDropHintBadgeView.swift:15): an `NSGlassEffectView` capsule.
/// The glass is the shared chip glass (``GlassLevel/chip``: the theme's tint, as tooltips and shortcut
/// hint chips), so it takes the terminal's theme; frosted before macOS 26, the opaque popup surface
/// under Reduce Transparency. Hover and press fill the pill inside the glass.
final class TerminalSizedForChip: NSView {
    private struct LayoutKey: Equatable {
        let bounds: NSRect
        let hasSurface: Bool
    }

    private let glyph = ThemedImageView()
    private let label = ThemedLabel(labelWithString: "")
    private let stack = NSStackView()
    private var cachedGlyph: (symbol: String, image: NSImage)?
    private var cachedGenericGlyph: NSImage?
    private var appliedLayoutKey: LayoutKey?
    private var hasAppliedShow = false
    var showApplyCount = 0
    var layoutApplyCount = 0
    var resolveSymbol: @MainActor (String) -> NSImage? = { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
    /// The pill's glass, made when the chip first shows (a hidden glass view still lays out its host on
    /// every frame of a pane motion, `PaneZoomIndicatorView`).
    private(set) var surface: OverlaySurfaceView?
    /// The hover and press fill: over the glass, under the glyph and the digits.
    private let hoverFill = NSView()
    private lazy var hover = ChromeHover(hoverFill, cornerRadius: Self.height / 2, behindContent: true)
    /// The chip was clicked (or pressed with VoiceOver): open Connected Devices over it.
    var onOpen: (@MainActor () -> Void)?
    private(set) var shown: TerminalSizedFor?

    /// Space before the glyph and after the digits (classic's capsule: `.padding(.horizontal, 10)`).
    static let horizontalPadding: CGFloat = 10
    /// Space above and below the digits (classic's capsule: `.padding(.vertical, 5)`).
    static let verticalPadding: CGFloat = 5
    /// Space between the glyph and the digits (classic's capsule: `HStack(spacing: 5)`).
    static let spacing: CGFloat = 5

    /// The pill's height: the digits' line and the padding above and below (24 pt at the default text size).
    static var height: CGFloat { (TypeScale.captionLineHeight + verticalPadding * 2).rounded(.up) }

    /// The digits: 11 pt with even digits (classic's capsule's 11 pt label; classic's size chip's
    /// monospaced digits), in the scale's emphasis weight (classic's medium is off the type scale).
    static var digitsFont: NSFont { Typography.system(.monospacedDigit, size: TypeScale.caption, weight: TypeScale.emphasis) }

    /// The glyph: 10 pt semibold at the default text size, one point under the digits (classic's capsule's
    /// `.font(.system(size: 10, weight: .semibold))`). Like the digits and the height, it is read from
    /// Interface Size when the chip is made (as the flat chip's sizes were).
    static var glyphConfiguration: NSImage.SymbolConfiguration {
        NSImage.SymbolConfiguration(pointSize: TypeScale.caption * 10 / 11, weight: TypeScale.emphasis)
    }

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        hoverFill.wantsLayer = true
        hoverFill.layer?.cornerCurve = .continuous
        hoverFill.translatesAutoresizingMaskIntoConstraints = true
        addSubview(hoverFill)
        label.font = Self.digitsFont
        label.ink = .primary
        label.lineBreakMode = .byClipping
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        glyph.symbolConfiguration = Self.glyphConfiguration
        glyph.ink = .secondary
        glyph.setContentHuggingPriority(.required, for: .horizontal)
        glyph.imageScaling = .scaleProportionallyDown
        stack.setViews([glyph, label], in: .leading)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = Self.spacing
        stack.edgeInsets = NSEdgeInsets(top: 0, left: Self.horizontalPadding, bottom: 0, right: Self.horizontalPadding)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            heightAnchor.constraint(equalToConstant: Self.height),
        ])
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityHelp(ModuleResourceBundle.terminal.text("terminal.sizedFor.help", defaultValue: "Shows Connected Devices"))
        // The glyph lights to the digits' ink while the pointer is on the chip, as classic's glass
        // controls do (`foregroundStyle(isHovered ? .primary : .secondary)`).
        hover.followPointer(onChange: { [weak self] in self?.applyHoverInk() })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        hover.refresh(animated: false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        hover.refresh(animated: false)
    }

    private func applyHoverInk() {
        let lit = hover.state.hovering || hover.state.pressed
        let ink: ThemeInk = lit ? .primary : .secondary
        if glyph.ink != ink { glyph.ink = ink }
    }

    /// The pill's glass, made on the first show and kept, under the hover fill and the content.
    private func makeSurface() -> OverlaySurfaceView {
        if let surface { return surface }
        let glass = Glass.makeOverlayPanel(cornerRadius: Self.height / 2, interactive: false)
        // Small glass on one line, as tooltips and shortcut hint chips: the theme's tint at 1.5 times its alpha.
        glass.tintLevel = .chip
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.frame = bounds
        addSubview(glass, positioned: .below, relativeTo: hoverFill)
        surface = glass
        return glass
    }

    override func layout() {
        super.layout()
        let key = LayoutKey(bounds: bounds, hasSurface: surface != nil)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        let radius = Self.cornerRadius(for: bounds.size)
        if let surface {
            if surface.frame != bounds { surface.frame = bounds }
            if surface.cornerRadius != radius { surface.cornerRadius = radius }
        }
        if hoverFill.frame != bounds { hoverFill.frame = bounds }
        if hover.cornerRadius != radius { hover.cornerRadius = radius }
    }

    // MARK: Shape

    /// The pill's corner: half its height, a capsule (classic's `Capsule()`; `cornerRadius = height / 2`
    /// in its glass badge). Concentric nesting does not apply to a capsule.
    static func cornerRadius(for size: CGSize) -> CGFloat {
        max(0, min(size.width, size.height) / 2)
    }

    // MARK: Clicks

    /// The whole chip takes the click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { return super.mouseDown(with: event) }
        hover.state.pressed = true
        applyHoverInk()
    }

    override func mouseUp(with event: NSEvent) {
        guard hover.state.pressed else { return }
        hover.state.pressed = false
        applyHoverInk()
        if bounds.contains(convert(event.locationInWindow, from: nil)) { open() }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, hover.state.pressed {
            hover.state.pressed = false
            applyHoverInk()
        }
    }

    override func accessibilityPerformPress() -> Bool {
        open()
        return true
    }

    private func open() {
        guard shown != nil else { return }
        onOpen?()
    }

    // MARK: Showing

    /// Shows `sizedFor` (nil hides it). It fades in on `fadeIn` when it appears; a later change
    /// of owner or grid only changes the glyph and the numbers.
    func show(_ sizedFor: TerminalSizedFor?) {
        let targetHidden = sizedFor == nil
        if hasAppliedShow, shown == sizedFor, isHidden == targetHidden { return }
        hasAppliedShow = true
        showApplyCount += 1
        shown = sizedFor
        guard let sizedFor else {
            if !isHidden { isHidden = true }
            return
        }
        let long = Self.text(for: sizedFor)
        _ = makeSurface()
        let dims = Self.dimensions(sizedFor)
        if label.stringValue != dims { label.stringValue = dims }
        let image = resolvedGlyph(for: sizedFor.symbol)
        if glyph.image !== image { glyph.image = image }
        if toolTip != long { toolTip = long }
        setAccessibilityLabel(long)
        if isHidden, let layer {
            let seconds = Motion.overlays.duration(.fadeIn)
            if seconds > 0 {
                // motion-allow: a fade on Motion's .fadeIn duration and fadeCurve, skipped when Motion says 0
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = seconds
                fade.timingFunction = Motion.fadeCurve
                layer.add(fade, forKey: "terminalSizedFor.reveal")
            }
        }
        if isHidden { isHidden = false }
    }

    private func resolvedGlyph(for symbol: String) -> NSImage? {
        if let cached = cachedGlyph, cached.symbol == symbol { return cached.image }
        if let image = resolveSymbol(symbol) {
            cachedGlyph = (symbol, image)
            return image
        }
        guard symbol != TerminalSizedFor.genericSymbol else { return nil }
        if let cachedGenericGlyph { return cachedGenericGlyph }
        let fallback = resolveSymbol(TerminalSizedFor.genericSymbol)
        if let fallback { cachedGenericGlyph = fallback }
        return fallback
    }

    /// What the chip reads: the grid this pane shows, `54×44`.
    static func dimensions(_ sizedFor: TerminalSizedFor) -> String {
        "\(sizedFor.grid.columns)×\(sizedFor.grid.rows)"
    }

    /// The chip's tooltip and accessibility label: "Sized for Maya's iPhone · 54×44", "Sized for
    /// another window · 150×42", "Fixed size · 80×24".
    static func text(for sizedFor: TerminalSizedFor, strings: ModuleResourceBundle = .terminal) -> String {
        let cols = sizedFor.grid.columns
        let rows = sizedFor.grid.rows
        if sizedFor.fixedSize {
            return strings.text("terminal.sizedFor.fixed", defaultValue: "Fixed size · \(cols)×\(rows)")
        }
        if sizedFor.sameDevice {
            return strings.text("terminal.sizedFor.anotherWindow", defaultValue: "Sized for another window · \(cols)×\(rows)")
        }
        let name = deviceName(sizedFor, strings: strings)
        return strings.text("terminal.sizedFor", defaultValue: "Sized for \(name) · \(cols)×\(rows)")
    }

    /// The owner's own name, else its kind (product names are not translated), else "another device".
    private static func deviceName(_ sizedFor: TerminalSizedFor, strings: ModuleResourceBundle) -> String {
        if let name = sizedFor.deviceName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        switch sizedFor.deviceKind {
        case "iphone": return "iPhone"
        case "ipad": return "iPad"
        case "mac": return "Mac"
        default: return strings.text("terminal.sizedFor.anotherDevice", defaultValue: "another device")
        }
    }
}
