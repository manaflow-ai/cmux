public import AppKit

/// A text field for short-lived editors (inline renames, dialog fields) that keeps its colors in
/// its theme scope while it is open: a theme change repaints the scope and calls
/// `viewDidChangeEffectiveAppearance`, which re-applies the field's colors and those of its
/// active field editor (text, caret, selection). Its placeholder is the scope's secondary ink, never
/// macOS's gray. It draws no focus ring: it sits inside a styled container whose own state shows
/// focus, and AppKit's ring is a system-blue square around the field (cx-ncc.57).
public final class ThemedTextField: NSTextField, ThemedTextInput {
    /// The fill behind the text, resolved in the field's scope.
    public var fill: @MainActor () -> NSColor = { Palette.windowBackground }
    /// The text's ink, resolved in the field's scope: an inline rename takes the ink of the label it
    /// edits in place, so the text keeps its color as editing starts.
    struct ThemeColorKey: Equatable {
        struct ChannelKey: Equatable {
            let red, green, blue, alpha: CGFloat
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

        let fill: ChannelKey
        let ink: ChannelKey
        let secondary: ChannelKey
        let caret: ChannelKey
        let selection: ChannelKey
        let placeholder: String?
        let font: NSFont
        let editorID: ObjectIdentifier?
    }

    public var ink: @MainActor () -> NSColor = { Palette.textPrimary }
    private var placeholderText: String?
    /// AppKit's own placeholder bookkeeping while the themed one is set is not the caller's.
    private var applyingColors = false
    private var appliedColorKey: ThemeColorKey?
    var onApplyThemeColors: (@MainActor () -> Void)?
    /// Called with true when the field takes the keyboard and false when its edit ends, for a
    /// container that shows focus (`ThemedFieldBox`).
    public var onEditingChange: ((Bool) -> Void)?

    /// The placeholder carries its own font: it follows the field's.
    public override var font: NSFont? {
        didSet { if font != oldValue { applyThemeColors() } }
    }

    /// Every themed field uses ``MenuEditingTextFieldCell``: in a menu item (an app scene's `TextField`
    /// in the menu bar menu) it edits with a ``MenuFieldEditor``, so ⌘A, ⌘C, ⌘V, ⌘X and ⌘Z work there;
    /// anywhere else it edits with the window's stock field editor, as before.
    public override class var cellClass: AnyClass? {
        get { MenuEditingTextFieldCell.self }
        set {}
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        focusRingType = .none
    }

    /// Drawn in the scope's secondary ink (`Palette.textSecondary`): a placeholder names what the
    /// field takes, so it reads at 4.5:1 (the tertiary ink held 3.61:1 in the browser's Find bar).
    public override var placeholderString: String? {
        get { placeholderText }
        set {
            guard !applyingColors, newValue != placeholderText else { return }
            placeholderText = newValue
            applyThemeColors()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeColors()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        // AppKit reuses a single shared NSTextView field editor per window and mutates its
        // colors on attach/detach, so force a fresh theme pass when taking focus.
        if became || currentEditor() != nil { appliedColorKey = nil }
        applyThemeColors()
        if became { onEditingChange?(true) }
        return became
    }

    public override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        appliedColorKey = nil
        // Return on a field with an action can select the text again inside `super` (editing goes
        // on): report the state after it, not a bare false.
        onEditingChange?(currentEditor() != nil)
    }

    public func applyThemeColors() {
        guard !applyingColors else { return }
        applyingColors = true
        defer { applyingColors = false }
        performWithTheme {
            let nextFill = fill()
            let nextInk = ink()
            let key = makeThemeColorKey(fill: nextFill, ink: nextInk, placeholder: placeholderText)
            if let key, appliedColorKey == key { return }
            applyThemedFieldColors(fill: nextFill, placeholder: placeholderText, ink: nextInk)
            appliedColorKey = key
            onApplyThemeColors?()
        }
    }
}

/// `ThemedTextField`'s colors on a secure field (a dialog's password or token): its characters
/// never reach the screen or the pasteboard.
public final class ThemedSecureTextField: NSSecureTextField, ThemedTextInput {
    /// The fill behind the text, resolved in the field's scope.
    public var fill: @MainActor () -> NSColor = { Palette.windowBackground }
    private var placeholderText: String?
    /// AppKit's own placeholder bookkeeping while the themed one is set is not the caller's.
    private var applyingColors = false
    private var appliedColorKey: ThemedTextField.ThemeColorKey?
    var onApplyThemeColors: (@MainActor () -> Void)?
    /// Called with true when the field takes the keyboard and false when its edit ends, for a
    /// container that shows focus (`ThemedFieldBox`).
    public var onEditingChange: ((Bool) -> Void)?

    /// The placeholder carries its own font: it follows the field's.
    public override var font: NSFont? {
        didSet { if font != oldValue { applyThemeColors() } }
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        focusRingType = .none
    }

    /// Drawn in the scope's secondary ink (`Palette.textSecondary`): a placeholder names what the
    /// field takes, so it reads at 4.5:1 (the tertiary ink held 3.61:1 in the browser's Find bar).
    public override var placeholderString: String? {
        get { placeholderText }
        set {
            guard !applyingColors, newValue != placeholderText else { return }
            placeholderText = newValue
            applyThemeColors()
        }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyThemeColors()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyThemeColors()
    }

    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        // AppKit reuses a single shared NSTextView field editor per window and mutates its
        // colors on attach/detach, so force a fresh theme pass when taking focus.
        if became || currentEditor() != nil { appliedColorKey = nil }
        applyThemeColors()
        if became { onEditingChange?(true) }
        return became
    }

    public override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        appliedColorKey = nil
        // Return on a field with an action can select the text again inside `super` (editing goes
        // on): report the state after it, not a bare false.
        onEditingChange?(currentEditor() != nil)
    }

    public func applyThemeColors() {
        guard !applyingColors else { return }
        applyingColors = true
        defer { applyingColors = false }
        performWithTheme {
            let nextFill = fill()
            let key = makeThemeColorKey(fill: nextFill, ink: Palette.textPrimary, placeholder: placeholderText)
            if let key, appliedColorKey == key { return }
            applyThemedFieldColors(fill: nextFill, placeholder: placeholderText)
            appliedColorKey = key
            onApplyThemeColors?()
        }
    }
}

/// A themed field (`ThemedTextField`, `ThemedSecureTextField`) that reports when it edits.
@MainActor
public protocol ThemedTextInput: NSTextField {
    var onEditingChange: ((Bool) -> Void)? { get set }
}

extension NSTextField {
    /// Sets `placeholder` as the field's placeholder in the active scope's hint ink
    /// (`Palette.textSecondary`) and the field's font, for a stock field whose host re-applies its
    /// colors on a theme change; nil removes it. theme-scoped
    public func applyThemedPlaceholder(_ placeholder: String?) {
        guard let placeholder, !placeholder.isEmpty else {
            setPlaceholderKeepingEdit(nil)
            return
        }
        setPlaceholderKeepingEdit(NSAttributedString(string: placeholder, attributes: [
            .foregroundColor: Palette.textSecondary,
            .font: font ?? Typography.body,
        ]))
    }

    /// The field's setter ends and restarts an active edit, which runs the end-editing and focus
    /// paths mid-typing; the cell's only redraws.
    public func setPlaceholderKeepingEdit(_ placeholder: NSAttributedString?) {
        // This cell draws its own placeholder, on the editor's line; AppKit's would sit above it.
        if let aligned = cell as? EditorAlignedTextFieldCell {
            aligned.drawnPlaceholder = placeholder
            return
        }
        guard currentEditor() != nil, let cell = cell as? NSTextFieldCell else {
            placeholderAttributedString = placeholder
            return
        }
        cell.placeholderAttributedString = placeholder
        needsDisplay = true
    }

    func makeThemeColorKey(fill: NSColor, ink: NSColor, placeholder: String?) -> ThemedTextField.ThemeColorKey? {
        let appearance = effectiveAppearance
        guard let fillKey = ThemedTextField.ThemeColorKey.ChannelKey(fill, appearance: appearance),
              let inkKey = ThemedTextField.ThemeColorKey.ChannelKey(ink, appearance: appearance),
              let secondaryKey = ThemedTextField.ThemeColorKey.ChannelKey(Palette.textSecondary, appearance: appearance),
              let caretKey = ThemedTextField.ThemeColorKey.ChannelKey(Palette.caret, appearance: appearance),
              let selectionKey = ThemedTextField.ThemeColorKey.ChannelKey(Palette.textSelection, appearance: appearance) else {
            return nil
        }
        return ThemedTextField.ThemeColorKey(
            fill: fillKey, ink: inkKey, secondary: secondaryKey, caret: caretKey, selection: selectionKey,
            placeholder: placeholder, font: font ?? Typography.body, editorID: currentEditor().map(ObjectIdentifier.init)
        )
    }

    /// Text, placeholder, fill and the active field editor's caret and selection in the active
    /// scope. theme-scoped
    func applyThemedFieldColors(fill: NSColor, placeholder: String?, ink: NSColor = Palette.textPrimary) {
        backgroundColor = fill
        textColor = ink
        applyThemedPlaceholder(placeholder)
        guard let editor = currentEditor() as? NSTextView else { return }
        editor.textColor = ink
        editor.insertionPointColor = Palette.caret
        editor.selectedTextAttributes = [.backgroundColor: Palette.textSelection]
    }
}
