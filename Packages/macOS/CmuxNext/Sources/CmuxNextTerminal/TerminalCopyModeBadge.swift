public import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// The "vim" pill in the terminal's top-right corner while copy mode is on
/// (the old app's copy-mode indicator). The theme's raised surface and a
/// hairline, like the status pill, never macOS's HUD material. Clicks go to
/// the terminal below.
final class TerminalCopyModeBadge: NSView {
    private struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        @MainActor
        init?(_ color: NSColor, in appearance: NSAppearance) {
            var resolved: NSColor?
            appearance.performAsCurrentDrawingAppearance {
                resolved = color.usingColorSpace(.extendedSRGB)
            }
            guard let resolved else { return nil }
            red = resolved.redComponent
            green = resolved.greenComponent
            blue = resolved.blueComponent
            alpha = resolved.alphaComponent
        }
    }

    private struct ThemeKey: Equatable {
        let background: ColorKey
        let border: ColorKey
        let scale: CGFloat
    }

    private var appliedThemeKey: ThemeKey?
    var onApplyThemeColors: (@MainActor () -> Void)?

    static var text: String {
        String(localized: "terminal.copyMode.indicator", defaultValue: "vim", bundle: .localizedModule)
    }

    override func layout() {
        super.layout()
        let radius = Metrics.capsuleRadius(bounds.size) // a pill: half its height
        if layer?.cornerRadius != radius { layer?.cornerRadius = radius }
    }

    init() {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.borderWidth = Metrics.lineWidth(1)

        let icon = ThemedImageView(image: NSImage.icon(.terminalCopymode, size: 14))
        icon.ink = .secondary
        let label = ThemedLabel(labelWithString: Self.text)
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        for view in [icon, label] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(Self.text)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeColors()
        needsDisplay = true
    }

    private func applyThemeColors() {
        let scale = window?.backingScaleFactor ?? 2
        performWithTheme {
            let background = Palette.elevatedBackground
            let border = Palette.separator
            let key: ThemeKey?
            if let bgKey = ColorKey(background, in: effectiveAppearance),
               let borderKey = ColorKey(border, in: effectiveAppearance) {
                key = ThemeKey(background: bgKey, border: borderKey, scale: scale)
            } else {
                key = nil
            }
            if let key, appliedThemeKey == key { return }
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = Palette.elevatedBackground.cgColor
                layer?.borderColor = Palette.separator.cgColor
            }
            appliedThemeKey = key
            onApplyThemeColors?()
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
