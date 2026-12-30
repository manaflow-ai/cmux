import AppKit
import CmuxNextDesign

/// The omnibar text field. It uses its own field editor
/// (`OmnibarFieldEditor`) and is the only `OmnibarFieldSurface`: the effect
/// applier writes it, nothing else does.
final class AddressField: ChromeTextField, OmnibarFieldSurface {
    /// The omnibar's own size, so the base field's density binding sets the same font as the address bar's.
    override var densityFont: NSFont { OmnibarStyle.font }
    /// The bar's inks (`OmnibarInk`), not the theme's: the field draws on the bar's fill, glass or card.
    override var themedTextColor: NSColor { OmnibarStyle.textPrimary } // theme-scoped
    override var themedPlaceholderColor: NSColor { // theme-scoped
        isInNewTabRow ? OmnibarStyle.newTabMutedInk : OmnibarStyle.textSecondary
    }
    /// The theme's caret when it reads on the bar, else the primary ink.
    override var themedCaretColor: NSColor { // theme-scoped
        let ink = OmnibarStyle.ink
        return ink.reads(Palette.caret) ? Palette.caret : ink.primaryColor
    }

    var onFocus: (() -> Void)?
    var onPasteAndGo: (() -> Void)?
    var pasteAndGoTitle: (() -> String?)?
    /// The address bar's own items at the end of the context menu ("Always
    /// Show Full URLs", "Manage Search Engines…").
    var extraMenuItems: (() -> [NSMenuItem])?
    weak var sink: (any OmnibarFieldEditorSink)? {
        didSet { (cell as? AddressFieldCell)?.setSink(sink) }
    }
    /// Bench marks (`debug.omnibar_bench`): nil outside a bench run.
    var probe: ((String) -> Void)? {
        didSet { (cell as? AddressFieldCell)?.setProbe(probe) }
    }

    override class var cellClass: AnyClass? {
        get { AddressFieldCell.self }
        set {}
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // A URL field. Without a content type, AppKit's AutoFill heuristic
        // treats the focused field as a possible one-time-code field and
        // asks the ViewBridge service for a code list, synchronously on the
        // main thread; with no console session (headless test hosts) that
        // call blocks for seconds to minutes.
        contentType = .URL
        // The address fades at the field's end; AppKit's hover copy of the whole text drew over the toolbar
        // (`AddressFieldCell.expansionFrame`).
        allowsExpansionToolTips = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var editor: OmnibarFieldEditor? { currentEditor() as? OmnibarFieldEditor }
    private var isForwardingRightMouse = false
    private struct ColorKey: Equatable {
        let red, green, blue, alpha: CGFloat
        init(_ c: NSColor) { red = c.redComponent; green = c.greenComponent; blue = c.blueComponent; alpha = c.alphaComponent }
    }
    private struct RestRenderKey: Equatable {
        let text: String, style: OmnibarPresentation.Style, font: NSFont, primary: ColorKey, pathColor: ColorKey?
    }
    /// The last written style, so a theme change can recolor the text.
    private var lastStyle: OmnibarPresentation.Style = .plain
    private var renderedRestKey: RestRenderKey?

    // AppKit refuses the keyboard to a selectable field that is not editable
    // (a read-only sign-in bar): Cmd-L would do nothing there. The bar still
    // takes it, to select and copy the address.
    override var acceptsFirstResponder: Bool { super.acceptsFirstResponder || (isEnabled && isSelectable) }

    /// A new width while the field edits (a window or divider resize) moves the fade over a long address's hidden
    /// ends (`OmnibarFieldEditor.updateOverflowFade`).
    override func layout() {
        super.layout()
        editor?.updateOverflowFade()
    }

    override func textDidChange(_ notification: Notification) {
        renderedRestKey = nil
        super.textDidChange(notification)
        // The cell draws the placeholder under the editor: show or hide it with the text.
        needsDisplay = true
    }

    override func textDidEndEditing(_ notification: Notification) {
        renderedRestKey = nil
        super.textDidEndEditing(notification)
    }

    override func becomeFirstResponder() -> Bool {
        probe?("field.becomeFirstResponder")
        let accepted = super.becomeFirstResponder()
        probe?("field.becameFirstResponder")
        if accepted {
            renderedRestKey = nil
            performWithTheme {
                (currentEditor() as? NSTextView)?.selectedTextAttributes = [.backgroundColor: OmnibarStyle.selection]
            }
            onFocus?()
        }
        return accepted
    }

    override func mouseDown(with event: NSEvent) {
        // AppKit focuses the field and forwards the click to the field
        // editor (which reports the up); the focus coordinator sees the
        // responder change. Select-all on the focusing click is a state
        // machine rule.
        probe?("field.mouseDown")
        sink?.fieldEditorMouseDown(clickCount: event.clickCount, button: .left, word: nil)
        super.mouseDown(with: event)
        probe?("field.tracked")
        if event.omnibarDragged(to: NSApp.currentEvent) { sink?.fieldEditorMouseDragged() }
        sink?.fieldEditorMouseUp()
        probe?("field.mouseUpDone")
    }

    /// A right-click on the unfocused omnibar focuses it and
    /// selects all before the context menu opens. The field editor then
    /// runs its own menu (with Paste and Go).
    override func rightMouseDown(with event: NSEvent) {
        // The field editor passes an unhandled right-click to its next
        // responder, this field: never forward it back.
        guard !isForwardingRightMouse else { return }
        isForwardingRightMouse = true
        defer { isForwardingRightMouse = false }
        sink?.fieldEditorMouseDown(clickCount: event.clickCount, button: .right, word: nil)
        if currentEditor() == nil { window?.makeFirstResponder(self) }
        if let editor = currentEditor() as? NSTextView {
            editor.rightMouseDown(with: event)
        } else {
            super.rightMouseDown(with: event)
        }
        sink?.fieldEditorMouseUp()
    }

    /// The I-beam over the text at rest and while editing (`OmnibarPointer`);
    /// while editing the field editor adds its own I-beam over its text.
    override func resetCursorRects() {
        // In a layout screen the toolbar row's rule gives the I-beam from the screen's one area (`ArrowCursorView`).
        if isServedByPanePointerArea {
            installedCursor = OmnibarPointer.cursor(.text)
            return
        }
        if isFieldEditorActive {
            super.resetCursorRects()
        } else {
            addCursorRect(bounds, cursor: OmnibarPointer.cursor(.text).cursor)
        }
        installedCursor = OmnibarPointer.cursor(.text)
    }

    /// The cursor AppKit last asked this field to install over its text
    /// (`debug.omnibar`): nil until AppKit built the field's cursor rects.
    private(set) var installedCursor: OmnibarPointer.Cursor?

    // MARK: OmnibarFieldSurface

    var isFieldEditorActive: Bool { currentEditor() != nil }
    var currentText: String { currentEditor()?.string ?? stringValue }
    var currentSelection: NSRange { currentEditor()?.selectedRange ?? NSRange(location: 0, length: 0) }
    var hasMarkedText: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() ?? false }

    /// A theme change recolors the text in place: the field editor keeps
    /// its text and selection, the resting text is written again.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        recolor()
    }

    /// A theme repaint reaches only the views under a scope's roots and windows. The browser
    /// chrome is out of the window when a tab moves to another pane or window, or while an agent
    /// drives it off screen; a theme change meanwhile that keeps light or dark brings no
    /// appearance change on return, and the text kept the old theme's ink on the new theme's bar
    /// (https://github.com/manaflow-ai/cmux/issues/42436). Recolor on entering a window, as the
    /// pill does (`OmnibarPillView.viewDidMoveToWindow`).
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { recolor() }
    }

    /// Re-reads the bar's ink: the text, placeholder and caret (a look change; `AddressBarView.repaintInk`).
    func repaintInk() {
        reapplyColors()
        recolor()
    }

    private func recolor() {
        if let editor = currentEditor() as? NSTextView {
            renderedRestKey = nil
            performWithTheme {
                let color = OmnibarStyle.textPrimary
                if let storage = editor.textStorage {
                    storage.addAttribute(.foregroundColor, value: color, range: NSRange(location: 0, length: storage.length))
                }
                editor.typingAttributes[.foregroundColor] = color
                editor.insertionPointColor = themedCaretColor
                editor.selectedTextAttributes = [.backgroundColor: OmnibarStyle.selection]
            }
        } else {
            write(stringValue, style: lastStyle)
        }
    }

    func write(_ text: String, style: OmnibarPresentation.Style) {
        performWithTheme { writeScoped(text, style: style) }
    }

    /// A density change sets the font in place, as a theme change recolors:
    /// the field editor keeps its text, selection and marked text, the
    /// resting text is written again. Writing the editor's text replaced it,
    /// which dropped an input method's composition and moved the caret.
    /// While editing this sets the font only: `text` and `style` apply to
    /// the resting field, so a new text or style goes through `write`.
    func restyle(_ text: String, style: OmnibarPresentation.Style) {
        let font = self.font ?? OmnibarStyle.font
        guard let editor = currentEditor() as? NSTextView else {
            write(text, style: style)
            return
        }
        renderedRestKey = nil
        if let storage = editor.textStorage {
            storage.beginEditing()
            storage.addAttribute(.font, value: font, range: NSRange(location: 0, length: storage.length))
            storage.endEditing()
        }
        editor.typingAttributes[.font] = font
        // TextKit 2 keeps the laid-out glyphs at the old size until their layout is invalidated: the typed text kept the
        // previous density's size after a density change while editing (Lucas 2026-11-16: "after switching densities it
        // got smaller").
        if let layout = editor.textLayoutManager {
            layout.invalidateLayout(for: layout.documentRange)
            layout.ensureLayout(for: layout.documentRange)
        }
        editor.needsDisplay = true
        (editor as? OmnibarFieldEditor)?.settleLine() // the line has a new width: its fade and the caret's room follow
    }

    // theme-scoped: called only inside performWithTheme
    private func writeScoped(_ text: String, style: OmnibarPresentation.Style) {
        let font = font ?? OmnibarStyle.font
        // One read of the bar's ink per write (`OmnibarInk` fits it to every ground the bar shows).
        let ink = OmnibarStyle.ink
        let primary = ink.primaryColor
        if let editor = currentEditor() as? NSTextView {
            renderedRestKey = nil
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: primary]
            editor.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: attributes))
            editor.typingAttributes = attributes
            // The cell draws the placeholder under an empty editor (`EditorAlignedTextFieldCell`).
            needsDisplay = true
            return
        }
        lastStyle = style
        let pathColor: NSColor? = if case .compactURL = style { OmnibarStyle.urlPathColor(for: self, default: ink.secondaryColor) } else { nil }
        var resolvedPrimary: NSColor?, resolvedPath: NSColor?
        effectiveAppearance.performAsCurrentDrawingAppearance {
            resolvedPrimary = primary.usingColorSpace(.extendedSRGB)
            resolvedPath = pathColor?.usingColorSpace(.extendedSRGB)
        }
        let key: RestRenderKey? = resolvedPrimary.flatMap { p in
            if pathColor != nil && resolvedPath == nil { return nil }
            return RestRenderKey(text: text, style: style, font: font, primary: ColorKey(p), pathColor: resolvedPath.map(ColorKey.init))
        }
        if let key, renderedRestKey == key, attributedStringValue.string == text { return }
        switch style {
        case .plain:
            attributedStringValue = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: primary])
        case .compactURL(let url):
            let attributed = NSMutableAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: pathColor ?? ink.secondaryColor,
            ])
            let host = BrowserURLDisplay.hostRange(in: text, for: url) ?? NSRange(location: 0, length: (text as NSString).length)
            attributed.addAttribute(.foregroundColor, value: primary, range: host)
            attributedStringValue = attributed
        }
        renderedRestKey = key
    }

    func select(_ range: NSRange) {
        guard let editor = currentEditor() as? NSTextView else { return }
        editor.setSelectedRange(range)
        if range.length == 0 { editor.scrollRangeToVisible(range) }
    }

    // MARK: Paste and Go

    /// The field editor's context menu (the field is its delegate).
    @objc(textView:menu:forEvent:atIndex:) func textView(_ textView: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
        if let title = pasteAndGoTitle?() {
            let item = NSMenuItem(title: title, action: #selector(performPasteAndGo(_:)), keyEquivalent: "")
            item.target = self
            let paste = menu.items.firstIndex { $0.action == #selector(NSText.paste(_:)) }
            menu.insertItem(item, at: paste.map { $0 + 1 } ?? 0)
        }
        let extras = extraMenuItems?() ?? []
        if !extras.isEmpty {
            menu.addItem(.separator())
            extras.forEach(menu.addItem)
        }
        return menu
    }

    @objc private func performPasteAndGo(_ sender: Any?) {
        onPasteAndGo?()
    }
}
