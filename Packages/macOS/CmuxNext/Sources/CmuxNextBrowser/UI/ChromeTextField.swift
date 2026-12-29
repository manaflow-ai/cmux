import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import CmuxNextDesign
import CmuxNextIcons

/// Plain single-line field with no bezel, no focus ring, and a gray
/// selection instead of the accent-colored one.
class ChromeTextField: NSTextField {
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
        usesSingleLineMode = true
        lineBreakMode = .byTruncatingTail
        cell?.isScrollable = true
        cell?.wraps = false
        density.update { [weak self] in
            guard let self else { return }
            font = densityFont
            applyPlaceholder()
        }
        density.start()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The font the field takes at every density change. A subclass with its own size (the omnibar's field) returns it,
    /// so this binding and the subclass's never race to set two fonts (Lucas 2026-11-16: the omnibar's text came back
    /// at the body size after some density switches).
    var densityFont: NSFont { BrowserMetrics.bodyFont }

    /// The text, placeholder and caret colors, read inside the field's theme scope. A field on a surface of its own
    /// (the omnibar's, `AddressField`) returns the inks fitted to it.
    var themedTextColor: NSColor { Palette.textPrimary } // theme-scoped
    var themedPlaceholderColor: NSColor { Palette.textSecondary } // theme-scoped
    var themedCaretColor: NSColor { Palette.caret } // theme-scoped

    func setPlaceholder(_ text: String) {
        guard text != placeholderText else { return }
        placeholderText = text
        applyPlaceholder()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    private func applyColors() {
        performWithTheme { textColor = themedTextColor }
        applyPlaceholder()
        applyEditorColors()
    }

    /// Re-reads the field's colors (a change of the surface under it with no appearance change).
    func reapplyColors() { applyColors() }

    private func applyPlaceholder() {
        guard !placeholderText.isEmpty else { return }
        performWithTheme {
            let ink = themedPlaceholderColor
            let placeholderFont = font ?? BrowserMetrics.bodyFont
            if cachedPlaceholder?.text == placeholderText, cachedPlaceholder?.font == placeholderFont, cachedPlaceholder?.ink == ink {
                return
            }
            cachedPlaceholder = (placeholderText, placeholderFont, ink)
            setPlaceholderKeepingEdit(NSAttributedString(string: placeholderText, attributes: [
                .foregroundColor: ink,
                .font: placeholderFont,
            ]))
        }
    }

    private func applyEditorColors() {
        guard let editor = currentEditor() as? NSTextView else { return }
        performWithTheme {
            editor.insertionPointColor = themedCaretColor
            editor.selectedTextAttributes = [.backgroundColor: Palette.textSelection]
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { applyEditorColors() }
        return accepted
    }
}
