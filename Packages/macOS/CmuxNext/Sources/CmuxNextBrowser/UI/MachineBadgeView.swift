import AppKit
import CmuxNextDesign

/// The subtle gray chip that names the machine whose localhost a tab sees
/// (plans/cmux-next/remote-localhost.md section 6), at the trailing end of
/// the omnibar. Hidden while the page is not a loopback origin.
final class MachineBadgeView: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor) {
            guard let resolved = color.usingColorSpace(.extendedSRGB) else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let background: ColorKey
        let text: ColorKey
        let scale: CGFloat
    }

    private let label = ChromeLabel(labelWithString: "")
    private var hasShown = false
    private var appliedText = ""
    private var appliedHelp = ""
    private var appliedThemeKey: ThemeKey?
    private var appliedTextColorKey: ColorKey?
    var onShowWrite: (@MainActor () -> Void)?
    var onUpdateLayer: (@MainActor () -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Metrics.controlCornerRadius
        layer?.cornerCurve = .continuous
        translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = Typography.caption
        label.lineBreakMode = .byTruncatingTail
        // Beats the URL field (250) beside it: a long URL truncates, not the chip (cx-k9mc).
        label.setContentCompressionResistancePriority(.keepsTextWidth, for: .horizontal)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            heightAnchor.constraint(equalToConstant: 18),
            widthAnchor.constraint(lessThanOrEqualToConstant: 160),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        applyTextColor()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The badge takes the whole press (not its image or label) and the first
    /// one in a browser window that is not key: one click acts, as Chrome's
    /// omnibar buttons do (user, 2026-10-28, "click the star twice").
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The chip's menu (the host's machine actions); nil: no menu.
    var makeMenu: (() -> NSMenu?)?

    override func menu(for event: NSEvent) -> NSMenu? { NSMenu.withoutSystemItems(makeMenu?()) }

    override func mouseDown(with event: NSEvent) {
        guard let menu = makeMenu?() else { return super.mouseDown(with: event) }
        menu.popUp(positioning: nil, at: CmuxPopoverAnchor.menuPoint(for: menu, in: self, gap: PopupPlacement.defaultGap), in: self)
    }

    func show(text: String, help: String) {
        if hasShown, appliedText == text, appliedHelp == help { return }
        hasShown = true
        appliedText = text
        appliedHelp = help
        if label.stringValue != text { label.stringValue = text }
        setAccessibilityLabel(help) // it shows its words: no tooltip (a1315's cut 2)
        onShowWrite?()
        applyTextColor()
        updateLayer()
    }

    nonisolated override var wantsUpdateLayer: Bool { true }

    /// Re-reads the bar's ink (a look change: glass, transparency; `AddressBarView.repaintInk`).
    func repaintInk() { applyTextColor(); needsDisplay = true }

    private func applyTextColor() {
        performWithTheme {
            let background = Palette.hoverFill
            // The bar's ink on the plate (`OmnibarInk`; issue 50986).
            let text = OmnibarStyle.ink.iconColor(on: [background], bare: false)
            let key = ColorKey(text)
            if let key, appliedTextColorKey == key, label.textColor != nil { return }
            label.textColor = text
            appliedTextColorKey = key
        }
    }

    override func updateLayer() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let background = Palette.hoverFill
            let text = OmnibarStyle.ink.iconColor(on: [background], bare: false)
            let key: ThemeKey?
            if let bgKey = ColorKey(background), let textKey = ColorKey(text) {
                key = ThemeKey(background: bgKey, text: textKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            layer?.backgroundColor = background.cgColor
            appliedThemeKey = key
            onUpdateLayer?()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTextColor()
        needsDisplay = true
    }

    /// A theme repaint skips a badge outside a window: entering one redraws it in the shown theme's ink.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTextColor()
        if window != nil { needsDisplay = true }
    }
}
