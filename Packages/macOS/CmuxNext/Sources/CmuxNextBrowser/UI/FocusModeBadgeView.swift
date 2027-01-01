import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The badge at the trailing end of the omnibar while the page is in browser
/// focus mode (classic cmux's toolbar mode chip): a keyboard glyph and "Focus
/// Mode", or "Esc again to exit" once the first Escape armed the exit.
/// Clicking it leaves focus mode.
final class FocusModeBadgeView: NSView {
    private let label = ChromeLabel(labelWithString: "")
    private let glyph = NSImageView()
    struct PaintState: Equatable {
        let backgroundColor: CGColor
        let inkColor: CGColor
    }

    private(set) var isArmed: Bool?
    private(set) var appliedPaintState: PaintState?
    private var appliedHelp: String?
    /// Runs on click: the host leaves focus mode.
    var onPress: (() -> Void)?
    /// The text shown now (tests).
    var shownText: String { label.stringValue }
    /// The label's color now (tests).
    var shownTextColor: NSColor? { label.textColor }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.controlCornerRadius
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = Typography.caption
        label.setContentCompressionResistancePriority(.keepsTextWidth, for: .horizontal)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        // chrome-icons: allow Chrome has no focus mode; classic cmux's chip used the keyboard glyph.
        glyph.image = NSImage.icon(.keyboard, size: 12)
        glyph.image?.isTemplate = true
        addSubview(glyph)
        addSubview(label)
        NSLayoutConstraint.activate([
            glyph.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            glyph.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: 4),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 18),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("cmux.browser.focusModeBadge")
        show(armed: false)
        applyInk()
        updateLayer()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The badge takes the whole press (not its image or label) and the first
    /// one in a browser window that is not key: one click acts, as Chrome's
    /// omnibar buttons do (user, 2026-10-28, "click the star twice").
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func show(armed: Bool) {
        let nextText = armed ? Strings.focusModeArmed : Strings.focusModeActive
        let help = Strings.focusModeExitHelp(Strings.focusModeEscapeHint)
        guard isArmed != armed || label.stringValue != nextText || appliedHelp != help else { return }
        isArmed = armed
        appliedHelp = help
        label.stringValue = nextText
        setAccessibilityLabel(nextText)
        setAccessibilityHelp(help) // it shows its words: no tooltip (a1315's cut 2)
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) { onPress?() }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyInk()
        if window != nil { needsDisplay = true }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyInk()
        needsDisplay = true
    }

    private func applyInk() {
        performWithTheme {
            let ink = Palette.litGlyph
            if appliedPaintState?.inkColor == ink.cgColor, label.textColor != nil, glyph.contentTintColor != nil { return }
            label.textColor = ink
            glyph.contentTintColor = ink
        }
    }

    override func updateLayer() {
        // A lit chip in the theme's accent, never orange (Leo 2026-10-21: "the accent is never orange").
        performWithTheme {
            let bgCG = Palette.accentFill.withAlphaComponent(0.16).cgColor
            let inkCG = Palette.litGlyph.cgColor
            let nextState = PaintState(backgroundColor: bgCG, inkColor: inkCG)
            if appliedPaintState == nextState, layer?.backgroundColor == bgCG { return }
            if layer?.backgroundColor != bgCG { layer?.backgroundColor = bgCG }
            appliedPaintState = nextState
        }
    }
}
