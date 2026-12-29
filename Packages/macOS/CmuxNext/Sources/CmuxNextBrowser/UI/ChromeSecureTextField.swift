import AppKit
import CmuxNextDesign

/// The password field of the HTTP authentication prompt: `ChromeTextField`'s
/// look on a secure field (its characters never reach the screen or the
/// pasteboard).
final class ChromeSecureTextField: NSSecureTextField {
    private let density = DensityBinding()
    private var placeholderText = ""
    private(set) var cachedPlaceholder: (text: String, font: NSFont, ink: NSColor)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        isBezeled = false
        drawsBackground = false
        focusRingType = .none
        density.update { [weak self] in
            guard let self else { return }
            font = BrowserMetrics.bodyFont
            applyColors()
        }
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setPlaceholder(_ text: String) {
        guard text != placeholderText else { return }
        placeholderText = text
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    private func applyColors() {
        performWithTheme {
            textColor = Palette.textPrimary
            let ink = Palette.textSecondary
            let placeholderFont = font ?? BrowserMetrics.bodyFont
            if cachedPlaceholder?.text == placeholderText, cachedPlaceholder?.font == placeholderFont, cachedPlaceholder?.ink == ink {
                return
            }
            cachedPlaceholder = (placeholderText, placeholderFont, ink)
            setPlaceholderKeepingEdit(NSAttributedString(string: placeholderText, attributes: [
                .foregroundColor: ink, .font: placeholderFont,
            ]))
        }
    }
}
