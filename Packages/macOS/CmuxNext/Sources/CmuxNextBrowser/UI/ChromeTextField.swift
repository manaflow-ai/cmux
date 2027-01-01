import AppKit
import CmuxNextCompat
import CmuxNextWakeups
import CmuxNextDesign
import CmuxNextIcons

/// Plain single-line field with no bezel, no focus ring, and a gray
/// selection instead of the accent-colored one.
class ChromeTextField: NSTextField {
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

    private struct PlaceholderKey: Equatable {
        let text: String
        let font: NSFont
        let ink: ColorKey
    }

    private struct EditorInkKey: Equatable {
        let editorID: ObjectIdentifier
        let caret: ColorKey
        let selection: ColorKey
    }

    private let density = DensityBinding()
    private var placeholderText = ""
    private(set) var cachedPlaceholder: (text: String, font: NSFont, ink: NSColor)?
    private var cachedPlaceholderKey: PlaceholderKey?
    private var appliedTextColorKey: ColorKey?
    private var appliedEditorInkKey: EditorInkKey?
    private(set) final var textColorApplyCount = 0
    private(set) final var placeholderApplyCount = 0
    private(set) final var editorColorsApplyCount = 0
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
        performWithTheme {
            let ink = themedTextColor
            let key = ColorKey(ink)
            guard appliedTextColorKey != key else { return }
            appliedTextColorKey = key
            textColor = ink
            textColorApplyCount += 1
        }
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
            let key = PlaceholderKey(text: placeholderText, font: placeholderFont, ink: ColorKey(ink))
            guard cachedPlaceholderKey != key else { return }
            cachedPlaceholderKey = key
            cachedPlaceholder = (placeholderText, placeholderFont, ink)
            setPlaceholderKeepingEdit(NSAttributedString(string: placeholderText, attributes: [
                .foregroundColor: ink,
                .font: placeholderFont,
            ]))
            placeholderApplyCount += 1
        }
    }

    private func applyEditorColors() {
        guard let editor = currentEditor() as? NSTextView else { return }
        performWithTheme {
            let caret = themedCaretColor
            let selection = Palette.textSelection
            let caretKey = ColorKey(caret)
            let selectionKey = ColorKey(selection)
            let key = EditorInkKey(editorID: ObjectIdentifier(editor), caret: caretKey, selection: selectionKey)
            let aligned = ColorKey(editor.insertionPointColor) == caretKey
                && editor.selectedTextAttributes.count == 1
                && (editor.selectedTextAttributes[.backgroundColor] as? NSColor).map(ColorKey.init) == selectionKey
            guard appliedEditorInkKey != key || !aligned else { return }
            appliedEditorInkKey = key
            editor.insertionPointColor = caret
            editor.selectedTextAttributes = [.backgroundColor: selection]
            editorColorsApplyCount += 1
        }
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { applyEditorColors() }
        return accepted
    }
}
