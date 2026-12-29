public import AppKit
import CmuxTheme

/// The theme text color a label or glyph draws in, resolved in its scope.
public enum ThemeInk: Sendable {
    case primary, secondary, tertiary, danger

    /// theme-scoped
    @MainActor var color: NSColor {
        switch self {
        case .primary: Palette.textPrimary
        case .secondary: Palette.textSecondary
        case .tertiary: Palette.textTertiary
        case .danger: Palette.danger
        }
    }

    /// The same text colour in `tokens`.
    func rgb(_ tokens: ThemeTokens) -> ThemeRGB {
        switch self {
        case .primary: tokens.textPrimary
        case .secondary: tokens.textSecondary
        case .tertiary: tokens.textTertiary
        case .danger: tokens.danger
        }
    }

    /// The least contrast it reads at: a tertiary hint as a mark (3:1), the rest as text (4.5:1).
    var minimumContrast: Double { self == .tertiary ? ThemeTokens.minimumMarkContrast : ThemeTokens.minimumTextContrast }
}

/// A label whose text color follows its theme scope (room, workspace):
/// the color is read inside `performWithTheme` whenever the label joins a
/// window, shows or the theme changes, so it is never frozen at creation.
public final class ThemedLabel: ChromeLabel {
    struct ColorKey: Equatable {
        let red: CGFloat
        let green: CGFloat
        let blue: CGFloat
        let alpha: CGFloat

        init?(_ color: NSColor, appearance: NSAppearance) {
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

    private var appliedColorKey: ColorKey?
    private var applyingThemeColor = false
    var onApplyTextColor: (@MainActor () -> Void)?

    /// A style color read in the label's scope; nil draws `ink`.
    public var themeColor: (() -> NSColor)? {
        didSet { applyThemeColor() }
    }

    /// One of the theme's text colors, when `themeColor` is nil.
    public var ink: ThemeInk = .primary {
        didSet { if ink != oldValue || appliedColorKey == nil { applyThemeColor() } }
    }

    override public var textColor: NSColor? {
        didSet { if !applyingThemeColor { appliedColorKey = nil } }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColor()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeColor()
    }

    // A theme change does not reach a hidden view (a toast's detail until Details shows it), so
    // the color is read again when the label shows.
    override public func viewDidUnhide() {
        super.viewDidUnhide()
        applyThemeColor()
    }

    private func applyThemeColor() {
        performWithTheme {
            let color = themeColor?() ?? ink.color
            let key = ColorKey(color, appearance: effectiveAppearance)
            if let key, appliedColorKey == key { return }
            applyingThemeColor = true
            textColor = color
            applyingThemeColor = false
            appliedColorKey = key
            onApplyTextColor?()
        }
    }
}

/// An image view whose tint follows its theme scope, like `ThemedLabel`.
public final class ThemedImageView: NSImageView {
    private var appliedTintKey: ThemedLabel.ColorKey?
    private var applyingThemeTint = false
    var onApplyTintColor: (@MainActor () -> Void)?

    /// A style color read in the view's scope; nil tints with `ink`.
    public var themeTint: (() -> NSColor)? {
        didSet { applyThemeTint() }
    }

    /// One of the theme's text colors, when `themeTint` is nil.
    public var ink: ThemeInk? {
        didSet { if ink != oldValue || appliedTintKey == nil { applyThemeTint() } }
    }

    override public var contentTintColor: NSColor? {
        didSet { if !applyingThemeTint { appliedTintKey = nil } }
    }

    override public func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeTint()
    }

    override public func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeTint()
    }

    // As `ThemedLabel`: a theme change does not reach a hidden view.
    override public func viewDidUnhide() {
        super.viewDidUnhide()
        applyThemeTint()
    }

    private func applyThemeTint() {
        guard themeTint != nil || ink != nil else { return }
        performWithTheme {
            let color = themeTint?() ?? ink?.color
            let key = color.flatMap { ThemedLabel.ColorKey($0, appearance: effectiveAppearance) }
            if let key, appliedTintKey == key { return }
            applyingThemeTint = true
            contentTintColor = color
            applyingThemeTint = false
            appliedTintKey = key
            onApplyTintColor?()
        }
    }
}
