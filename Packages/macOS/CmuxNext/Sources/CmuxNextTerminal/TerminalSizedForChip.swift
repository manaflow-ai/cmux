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
final class TerminalSizedForChip: NSView {
    private let glyph = NSImageView()
    private let label = ThemedLabel(labelWithString: "")
    private let stack = NSStackView()
    private lazy var hover = ChromeHover(self)
    /// The chip was clicked (or pressed with VoiceOver): open Connected Devices over it.
    var onOpen: (@MainActor () -> Void)?
    private(set) var shown: TerminalSizedFor?

    /// The chip's height: a compact control, the find pill's row height less its inset.
    static let height: CGFloat = 22

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.borderWidth = Metrics.lineWidth(1)
        label.font = .monospacedDigitSystemFont(ofSize: TypeScale.detail, weight: TypeScale.emphasis)
        label.ink = .secondary
        label.lineBreakMode = .byClipping
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        glyph.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: TypeScale.detail, weight: TypeScale.emphasis)
        glyph.setContentHuggingPriority(.required, for: .horizontal)
        glyph.imageScaling = .scaleProportionallyDown
        stack.setViews([glyph, label], in: .leading)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 9)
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
        hover.followPointer(onChange: { [weak self] in self?.applyThemeColors() })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeColors()
    }

    private func applyThemeColors() {
        performWithTheme {
            layer?.backgroundColor = Palette.elevatedBackground.cgColor
            layer?.borderColor = Palette.separator.cgColor
            glyph.contentTintColor = Palette.textSecondary
        }
    }

    override func layout() {
        super.layout()
        let radius = Self.cornerRadius(paneCornerRadius: Self.paneCornerRadius, chipInset: Metrics.panelInset, chipHeight: bounds.height)
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
        if hover.cornerRadius != radius { hover.cornerRadius = radius }
        hover.layout()
    }

    // MARK: Concentric corner

    /// The corner of the pane the chip sits in, by the window-concentric rule (a1050): a floating
    /// pane's card, else the main pane's corner, concentric with the window across its gutter.
    static var paneCornerRadius: CGFloat {
        Metrics.floatingPanes ? Metrics.floatingPaneCornerRadius
            : Metrics.mainPaneCornerRadius(windowCornerRadius: Metrics.standardWindowCornerRadius)
    }

    /// The chip's radius, nested `chipInset` inside a pane corner of `paneCornerRadius` (at most half
    /// its height): a 10 pt main pane with a 6 pt inset gives 4 (ConcentricCorners' rule).
    static func cornerRadius(paneCornerRadius: CGFloat, chipInset: CGFloat, chipHeight: CGFloat) -> CGFloat {
        max(0, min(paneCornerRadius - chipInset, chipHeight / 2))
    }

    // MARK: Clicks

    /// The whole chip takes the click.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, frame.contains(point) else { return nil }
        return self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        hover.state.pressed = true
    }

    override func mouseUp(with event: NSEvent) {
        hover.state.pressed = false
        if bounds.contains(convert(event.locationInWindow, from: nil)) { open() }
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
        shown = sizedFor
        guard let sizedFor else {
            isHidden = true
            return
        }
        let long = Self.text(for: sizedFor)
        label.stringValue = Self.dimensions(sizedFor)
        glyph.image = NSImage(systemSymbolName: sizedFor.symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: TerminalSizedFor.genericSymbol, accessibilityDescription: nil)
        toolTip = long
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
        isHidden = false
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
