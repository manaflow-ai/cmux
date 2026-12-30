import AppKit
import CmuxNextDesign

/// The bubble's card: the theme's glass at the popover radius (``PopupStyle``), hosting the content
/// edge to edge. The host draws the popup shadow around it (``PopupHostView``).
final class ExtensionsMenuCardView: NSView {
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
        let material: OverlayMaterial
        let isDark: Bool
        let drawsLines: Bool
        let glassTint: ColorKey
        let windowBackground: ColorKey
        let textPrimary: ColorKey
        let textSecondary: ColorKey
        let hoverFill: ColorKey
        let separator: ColorKey
        let scale: CGFloat
        let opaqueOverlayLift: Double
        let cardOpacity: Double
    }

    let glass: OverlaySurfaceView
    let content: ExtensionsMenuView
    private var appliedThemeKey: AppliedThemeKey?
    var onApplyColors: (@MainActor () -> Void)?

    init(content: ExtensionsMenuView, style: ExtensionsMenuStyle = .standard) {
        self.content = content
        glass = Glass.makeMenuPanel(content: content, cornerRadius: style.cornerRadius)
        // The content sizes itself (``ExtensionsMenuView/update(_:site:)``) and the panel follows
        // it; resizing it with the card as well applied each change twice, so a bubble whose rows
        // changed while the card was another size opened shifted and clipped.
        content.autoresizingMask = []
        super.init(frame: content.frame)
        glass.translatesAutoresizingMaskIntoConstraints = true
        glass.autoresizingMask = [.width, .height]
        glass.frame = bounds
        addSubview(glass)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    /// The glass tint of the bubble's theme scope (the panel adopts the toolbar's scope).
    func applyColors() {
        let material = glass.material
        let isDark = themeTokens.isDark
        let drawsLines = Borders.drawsLines
        let scale = window?.backingScaleFactor ?? 2
        let opaqueOverlayLift = ChromeTunables.opaqueOverlayLift.value
        let cardOpacity = ChromeTunables.cardOpacity.value
        let shouldApply: Bool = performWithTheme {
            let key = AppliedThemeKey(
                material: material,
                isDark: isDark,
                drawsLines: drawsLines,
                glassTint: ColorKey(Palette.glassTint),
                windowBackground: ColorKey(Palette.windowBackground),
                textPrimary: ColorKey(Palette.textPrimary),
                textSecondary: ColorKey(Palette.textSecondary),
                hoverFill: ColorKey(Palette.hoverFill),
                separator: ColorKey(Palette.separator),
                scale: scale,
                opaqueOverlayLift: opaqueOverlayLift,
                cardOpacity: cardOpacity
            )
            guard appliedThemeKey != key else { return false }
            appliedThemeKey = key
            return true
        }
        guard shouldApply else { return }
        performWithTheme { glass.applyTheme() }
        onApplyColors?()
    }

    /// The card holds the keys when the bubble opens (no row highlighted until an arrow key).
    override var acceptsFirstResponder: Bool { true }
}
