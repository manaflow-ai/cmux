import AppKit
import CmuxNextDesign

/// The drag panel's back button: a chevron in a small circle with the shared
/// hover fill, taking the first click. It closes the panel and brings the
/// Computer Use window back. The panel puts a round `OnboardingCardView`
/// under it (`makeCircle()`), so it rests like the helper's row. The panel sits
/// over System Settings while cmux is in the background, so its hover tracks
/// in any window, not only the key one.
final class HelperPanelBackButton: NSButton {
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

    private struct LayoutKey: Equatable {
        let bounds: NSRect
        let cornerRadius: CGFloat
    }

    private struct AppliedThemeKey: Equatable {
        let isDark: Bool
        let tint: ColorKey
        let hoverFill: ColorKey
        let pressedFill: ColorKey
        let cornerRadius: CGFloat
    }

    /// The button's side (a rounded square, as round as a tab).
    static let side: CGFloat = 28
    // The button draws its chevron in its own layer: the fill is that layer's background, under it.
    private(set) lazy var hover = ChromeHover(self, cornerRadius: Metrics.buttonCornerRadius, behindContent: true)
    private var lastLayoutKey: LayoutKey?
    private var appliedThemeKey: AppliedThemeKey?
    var onLayoutHover: (@MainActor () -> Void)?
    var onApplyTheme: (@MainActor () -> Void)?

    convenience init(target: AnyObject?, action: Selector?) {
        let image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: OnboardingStrings.back) ?? NSImage()
        self.init(image: image, target: target, action: action)
        isBordered = false
        focusRingType = .none
        imagePosition = .imageOnly
        symbolConfiguration = .init(pointSize: 12, weight: TypeScale.emphasis)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityLabel(OnboardingStrings.back)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: Self.side), heightAnchor.constraint(equalToConstant: Self.side),
        ])
        applyTheme()
    }

    /// The resting circle to lay under the button.
    static func makeCircle() -> NSView { OnboardingCardView(cornerRadius: Metrics.buttonCornerRadius) }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let key = LayoutKey(bounds: bounds, cornerRadius: Metrics.buttonCornerRadius)
        guard lastLayoutKey != key else { return }
        lastLayoutKey = key
        hover.layout()
        onLayoutHover?()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        hover.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) { hover.state.hovering = true }
    override func mouseExited(with event: NSEvent) { hover.state.hovering = false }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTheme()
    }

    func applyTheme() {
        let isDark = themeTokens.isDark
        let cornerRadius = Metrics.buttonCornerRadius
        performWithTheme {
            let tint = Palette.textSecondary
            let key = AppliedThemeKey(
                isDark: isDark,
                tint: ColorKey(tint),
                hoverFill: ColorKey(Palette.hoverFill),
                pressedFill: ColorKey(Palette.pressedFill),
                cornerRadius: cornerRadius
            )
            guard appliedThemeKey != key else { return }
            appliedThemeKey = key
            contentTintColor = tint
            hover.refresh(animated: false)
            onApplyTheme?()
        }
    }
}
