package import AppKit
import CmuxNextCompat
import CmuxNextDesign
import CmuxNextIcons
import Observation

/// The TextBox strip under a terminal: the submit action button (click or Shift-Tab changes it),
/// the multi-line editor with its placeholder, and Add Files. It grows with its lines up to
/// ``maxLines``, then scrolls. Shows what its ``TextBoxModel`` holds.
package final class TextBoxView: NSView, NSTextViewDelegate {
    private struct ActionKey: Equatable {
        let symbol: String
        let title: String
    }

    private struct ColorKey: Equatable {
        let r: CGFloat
        let g: CGFloat
        let b: CGFloat
        let a: CGFloat

        init(_ color: NSColor) {
            let srgb = color.usingColorSpace(.sRGB) ?? color
            r = srgb.redComponent
            g = srgb.greenComponent
            b = srgb.blueComponent
            a = srgb.alphaComponent
        }
    }

    private struct LayoutKey: Equatable {
        let bounds: CGRect
        let lineHeight: CGFloat
    }

    package static let maxLines = 10
    private static let inset: CGFloat = 8
    private static let buttonSide: CGFloat = 24

    package let model: TextBoxModel
    package let textView = TextBoxTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 20))
    private let scroll = OverlayScrollView()
    private let placeholder = NSTextField(labelWithString: TextBoxStrings.placeholder)
    private let actionButton = NSButton()
    private let attachButton = NSButton()
    private let separator = NSBox()
    private var appliedActionKey: ActionKey?
    private var cachedLineHeight: (font: NSFont, height: CGFloat)?
    private var appliedLayoutKey: LayoutKey?
    private var appliedBackgroundColor: ColorKey?
    package var actionIconApplyCount = 0
    package var layoutApplyCount = 0
    package var layerPaintCount = 0
    /// Runs a registry action through the App (the cycle and attach buttons).
    package var perform: @MainActor (TextBoxCommand) -> Void = { _ in }

    package init(model: TextBoxModel) {
        self.model = model
        super.init(frame: NSRect(x: 0, y: 0, width: 400, height: 36))
        wantsLayer = true
        separator.boxType = .separator
        addSubview(separator)

        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.drawsBackground = false
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.delegate = self
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        // Thin, shown only while scrolling (SCROLLBARS-THIN).
        SystemScrollers.follow(scroll)
        addSubview(scroll)

        placeholder.textColor = .placeholderTextColor
        placeholder.font = textView.font
        addSubview(placeholder)

        for button in [actionButton, attachButton] {
            button.isBordered = false
            button.imagePosition = .imageOnly
            button.target = self
            addSubview(button)
        }
        actionButton.action = #selector(cycle(_:))
        // Shift-Tab picks the next action: the tooltip shows it as the action's shortcut.
        actionButton.themedToolTipShortcut = "⇧⇥"
        actionButton.setAccessibilityHelp(TextBoxStrings.cycleHelp)
        attachButton.action = #selector(attach(_:))
        attachButton.image = NSImage.icon(.composerAttach, size: 14)
        attachButton.setAccessibilityLabel(TextBoxStrings.addFiles)
        follow()
    }

    @available(*, unavailable)
    package required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The armed tracking of the model: one at a time, cancelled when the view is released.
    private var modelTracking: CancellableTracking.Held?

    /// Shows the model's text, action and visibility now and on every change.
    private func follow() {
        let ((text, action, visible), registration) = CancellableTracking.track {
            (model.text, model.action, model.isVisible)
        } onChange: { [weak self] in
            Task { @MainActor in self?.follow() }
        }
        modelTracking = registration.held
        if textView.string != text { textView.replaceText(text) }
        let nextActionKey = ActionKey(symbol: action.symbol, title: action.title)
        if appliedActionKey != nextActionKey {
            appliedActionKey = nextActionKey
            actionIconApplyCount += 1
            actionButton.image = NSImage.icon(symbol: action.symbol, size: 14)
            actionButton.setAccessibilityLabel(action.title)
            // The tooltip names the action (a1315: a name and a shortcut, one line); VoiceOver hears how to change it.
            actionButton.themedToolTip = action.title
        }
        if isHidden == visible { isHidden = !visible }
        refreshHeight()
    }

    /// Takes the editor's text into the model (the editor is what the user typed in).
    package func commitText() {
        if model.text != textView.string { model.text = textView.string }
    }

    package func textDidChange(_ notification: Notification) {
        commitText()
        refreshHeight()
    }

    private func refreshHeight() {
        let hidePlaceholder = !textView.string.isEmpty
        if placeholder.isHidden != hidePlaceholder { placeholder.isHidden = hidePlaceholder }
        superview?.needsLayout = true
        needsLayout = true
    }

    private var lineHeight: CGFloat {
        let font = textView.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        if let cached = cachedLineHeight, cached.font == font { return cached.height }
        let height = ceil(textView.layoutManager?.defaultLineHeight(for: font) ?? font.pointSize * 1.2)
        cachedLineHeight = (font, height)
        return height
    }

    /// The editor's height: its lines, at least one and at most ``maxLines``.
    private var editorHeight: CGFloat {
        let line = lineHeight
        var used = line
        if let manager = textView.layoutManager, let container = textView.textContainer {
            manager.ensureLayout(for: container)
            used = manager.usedRect(for: container).height
        }
        return min(max(line, ceil(used)), line * CGFloat(Self.maxLines))
    }

    package override var fittingSize: NSSize {
        NSSize(width: frame.width, height: editorHeight + Self.inset * 2)
    }

    private func place(_ view: NSView, _ rect: CGRect) { if view.frame != rect { view.frame = rect } }

    package override func layout() {
        super.layout()
        let line = lineHeight
        let key = LayoutKey(bounds: bounds, lineHeight: line)
        guard appliedLayoutKey != key else { return }
        appliedLayoutKey = key
        layoutApplyCount += 1

        let side = Self.buttonSide, inset = Self.inset
        place(separator, CGRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1))
        let actionFrame = CGRect(x: inset, y: inset + (line - side) / 2, width: side, height: side).integral
        place(actionButton, actionFrame)
        let attachFrame = CGRect(x: bounds.width - inset - side, y: actionFrame.minY, width: side, height: side)
        place(attachButton, attachFrame)
        let editor = CGRect(x: actionFrame.maxX + 6, y: inset, width: max(0, attachFrame.minX - 6 - actionFrame.maxX - 6),
                            height: max(0, bounds.height - inset * 2))
        place(scroll, editor)
        let minSize = NSSize(width: 0, height: editor.height)
        if textView.minSize != minSize { textView.minSize = minSize }
        let maxSize = NSSize(width: editor.width, height: .greatestFiniteMagnitude)
        if textView.maxSize != maxSize { textView.maxSize = maxSize }
        if textView.frame.width != editor.width { textView.setFrameSize(NSSize(width: editor.width, height: max(editor.height, textView.frame.height))) }
        place(placeholder, CGRect(x: editor.minX, y: editor.maxY - line, width: editor.width, height: line))
    }

    package override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    package override func updateLayer() {
        performWithTheme {
            let background = NSColor.controlBackgroundColor.withAlphaComponent(0.85)  // glass-opaque-allow: an editable text box's field fill (85%)
            let key = ColorKey(background)
            guard appliedBackgroundColor != key else { return }
            appliedBackgroundColor = key
            layerPaintCount += 1
            layer?.backgroundColor = background.cgColor
        }
    }

    package override var wantsUpdateLayer: Bool { true }

    @objc private func cycle(_ sender: Any?) { perform(.cycleSubmitAction) }

    @objc private func attach(_ sender: Any?) { perform(.attachFile) }
}
