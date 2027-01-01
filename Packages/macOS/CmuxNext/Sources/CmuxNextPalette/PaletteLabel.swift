import AppKit
import CmuxNextDesign

/// Text colors a palette label takes from its theme scope.
enum PaletteTone {
    case primary, secondary, tertiary

    /// theme-scoped: callers read it inside `performWithTheme`.
    var color: NSColor {
        switch self {
        case .primary: Palette.textPrimary
        case .secondary: Palette.textSecondary
        case .tertiary: Palette.textTertiary
        }
    }
}

/// A one-line label whose text color follows its view's theme scope: it
/// re-resolves on every theme change (`viewDidChangeEffectiveAppearance`)
/// and when its tone changes.
final class PaletteLabel: NSTextField {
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

    private struct ToneKey: Equatable {
        let color: ColorKey
        let scale: CGFloat
    }

    /// Nil leaves the color to the owner (attributed titles).
    var tone: PaletteTone? = .primary {
        didSet { if tone != oldValue || appliedToneKey == nil { applyTone() } }
    }
    override var textColor: NSColor? {
        didSet { appliedToneKey = nil }
    }
    /// The Design style this label draws in (`PaletteText.label`).
    var fontSource: (@MainActor () -> NSFont)?
    private var appliedToneKey: ToneKey?
    var onApplyTone: (@MainActor () -> Void)?

    /// Takes the current size of the label's style (a text size or density change).
    func refreshFont() {
        guard let font = fontSource?(), font != self.font else { return }
        self.font = font
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyTone()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyTone()
    }

    private func applyTone() {
        guard let tone else { return }
        performWithTheme {
            let color = tone.color
            let scale = window?.backingScaleFactor ?? 2
            let key = ColorKey(color, in: effectiveAppearance).map { ToneKey(color: $0, scale: scale) }
            if let key, appliedToneKey == key { return }
            textColor = color
            appliedToneKey = key
            onApplyTone?()
        }
    }
}

extension NSView {
    /// Every `PaletteLabel` below this view takes its style's current size.
    func refreshPaletteFonts() {
        (self as? PaletteLabel)?.refreshFont()
        subviews.forEach { $0.refreshPaletteFonts() }
    }
}
