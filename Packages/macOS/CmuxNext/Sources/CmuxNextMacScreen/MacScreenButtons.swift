import AppKit
import CmuxNextDesign

/// A button in the theme: `primary` is the accent fill (the default action),
/// `plain` a faint fill, `destructive` the danger color, `icon` a bare glyph
/// that fills on hover. A `hint` draws the key that presses it after the
/// title and binds that key (u2647), as `CmuxDialogActionButton` did.
@MainActor
final class MacScreenButton: NSButton, MacScreenInked {
    enum Role {
        case primary
        case plain
        case destructive
        case icon
    }

    let role: Role
    let compact: Bool
    let hint: CmuxDialogKeyHint?
    private let text: String
    private let symbol: String?
    private let onPress: () -> Void
    private var colors = MacScreenColors()
    private var hovering = false { didSet { if hovering != oldValue { refresh() } } }
    private var tracking: NSTrackingArea?
    struct TitleKey: Equatable {
        let font: NSFont
        let captionFont: NSFont?
        let color: NSColor
        let space2: CGFloat
    }
    struct IntrinsicKey: Equatable {
        let isSymbol: Bool
        let imageSize: NSSize
        let font: NSFont
        let captionFont: NSFont?
        let space2: CGFloat
        let horizontalPadding: CGFloat
        let minWidth: CGFloat
        let minHeight: CGFloat
    }
    private var cachedSymbolPointSize: CGFloat?
    private(set) var cachedTitleKey: TitleKey?
    private(set) var cachedIntrinsicSize: (key: IntrinsicKey, size: NSSize)?
    private var cachedSpaceWidth: (font: NSFont, width: CGFloat)?
    var measureSpaceWidth: @MainActor (NSFont) -> CGFloat = { font in
        (" " as NSString).size(withAttributes: [.font: font]).width
    } {
        didSet { cachedSpaceWidth = nil }
    }

    init(_ title: String, role: Role = .plain, compact: Bool = false, hint: CmuxDialogKeyHint? = nil, symbol: String? = nil,
         id: String? = nil, action: @escaping () -> Void) {
        self.role = role
        self.compact = compact
        self.hint = hint
        text = title
        self.symbol = symbol
        onPress = action
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        wantsLayer = true
        layer?.cornerCurve = .continuous
        target = self
        self.action = #selector(pressed)
        if let hint {
            keyEquivalent = hint.keyEquivalent
            keyEquivalentModifierMask = hint.modifierMask
        }
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
            imagePosition = .imageOnly
            self.title = ""
        }
        setContentHuggingPriority(.required, for: .horizontal)
        // Just under required: a long localized title truncates instead of breaking a fixed-width card.
        setContentCompressionResistancePriority(.init(999), for: .horizontal)
        setAccessibilityLabel(title)
        setAccessibilityHelp(hint?.spokenName)
        if let id { setAccessibilityIdentifier(id) }
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func pressed() { onPress() }

    /// The first click in an inactive window (the approval panel over another app) presses it.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// A state card's button: it takes the keyboard without Full Keyboard Access and draws the focus
    /// ring, so Tab reaches it and Space presses it (the card is all there is to act on in the pane).
    var takesKeyFocus = false {
        didSet { focusRingType = takesKeyFocus ? .exterior : .none }
    }

    override var acceptsFirstResponder: Bool { isEnabled && (takesKeyFocus || NSApp.isFullKeyboardAccessEnabled) }
    override var canBecomeKeyView: Bool { acceptsFirstResponder }
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        guard bounds.width > 0, bounds.height > 0, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let radius = max(0, min(layer?.cornerRadius ?? 0, min(bounds.width, bounds.height) / 2))
        if radius > 0 {
            ctx.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
            ctx.fillPath()
        } else {
            ctx.fill(bounds)
        }
    }

    /// An accessibility press (VoiceOver, an automation client) runs the button's action directly.
    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        onPress()
        return true
    }

    override var isEnabled: Bool { didSet { if isEnabled != oldValue { refresh() } } }
    override var isHighlighted: Bool { didSet { if isHighlighted != oldValue { refresh() } } }

    /// The key presses this button only while the keyboard is in its tab: Return typed into
    /// another pane of the window never presses a Mac Screen card's button.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard hint != nil, let window, let scope = keyScope else { return super.performKeyEquivalent(with: event) }
        guard let focused = window.firstResponder as? NSView, focused.isDescendant(of: scope) || scope.isDescendant(of: focused) else {
            return false
        }
        return super.performKeyEquivalent(with: event)
    }

    /// The Mac Screen tab or screen this button sits in.
    private var keyScope: NSView? {
        var view = superview
        while let candidate = view {
            if candidate is MacScreenPaneView || candidate is MacScreenTabView { return candidate }
            view = candidate.superview
        }
        return nil
    }

    func apply(_ colors: MacScreenColors) {
        self.colors = colors
        refresh()
    }

    /// Draws the title at the type scale's size now (a button made once, in the toolbar).
    func reloadType() { refresh() }

    private var labelFont: NSFont { role == .icon ? MacScreenType.body : MacScreenType.emphasized }
    private var horizontalPadding: CGFloat { role == .icon ? Metrics.space1 : (compact ? Metrics.space3 : Metrics.space4) }
    private var minHeight: CGFloat { role == .icon ? 24 : (compact ? 26 : 30) }

    override var intrinsicContentSize: NSSize {
        let padding = horizontalPadding
        let minW: CGFloat = role == .icon ? Metrics.space6 : 0
        let minH = minHeight
        let key = IntrinsicKey(
            isSymbol: symbol != nil,
            imageSize: image?.size ?? .zero,
            font: labelFont,
            captionFont: hint == nil ? nil : MacScreenType.caption,
            space2: Metrics.space2,
            horizontalPadding: padding,
            minWidth: minW,
            minHeight: minH
        )
        if let cached = cachedIntrinsicSize, cached.key == key { return cached.size }
        let content = image?.size ?? attributedTitle.size()
        let width = max(minW, ceil(content.width) + padding * 2)
        let result = NSSize(width: width, height: max(minH, ceil(content.height)))
        cachedIntrinsicSize = (key, result)
        return result
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        keepVisibleRectTrackingArea(&tracking, options: [.mouseEnteredAndExited, .activeAlways])
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { hovering = false }
    }

    private var foreground: NSColor {
        switch role {
        case .primary: colors.onAccent
        case .destructive: colors.danger
        case .plain: colors.primary
        case .icon: hovering ? colors.primary : colors.secondary
        }
    }

    private var fill: NSColor {
        let pressed = isHighlighted
        switch role {
        case .primary: return colors.accent.withAlphaComponent(colors.accent.alphaComponent * (pressed ? 0.75 : (hovering ? 0.9 : 1)))
        case .icon: return pressed ? colors.pressed : (hovering && isEnabled ? colors.hover : .clear)
        case .plain, .destructive: return pressed ? colors.pressed : (hovering ? colors.selection : colors.hover)
        }
    }

    private func refresh() {
        layer?.backgroundColor = fill.cgColor
        layer?.cornerRadius = Metrics.buttonCornerRadius
        layer?.borderWidth = (role == .plain || role == .destructive) && colors.borders ? 1 : 0
        layer?.borderColor = colors.separator.cgColor
        alphaValue = isEnabled ? 1 : 0.45
        let color = foreground
        let sizeChanged: Bool
        if symbol != nil {
            let pointSize = labelFont.pointSize
            sizeChanged = cachedSymbolPointSize != pointSize
            if sizeChanged {
                symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
                cachedSymbolPointSize = pointSize
            }
            if contentTintColor != color { contentTintColor = color }
        } else {
            let font = labelFont
            let captionFont: NSFont? = hint == nil ? nil : MacScreenType.caption
            let space2 = Metrics.space2
            let nextKey = TitleKey(font: font, captionFont: captionFont, color: color, space2: space2)
            sizeChanged = cachedTitleKey == nil || cachedTitleKey?.font != font
                || cachedTitleKey?.captionFont != captionFont || cachedTitleKey?.space2 != space2
            if cachedTitleKey != nextKey {
                cachedTitleKey = nextKey
                attributedTitle = title(color: color)
            }
        }
        if sizeChanged {
            cachedIntrinsicSize = nil
            invalidateIntrinsicContentSize()
        }
    }

    /// The title, then the key that presses it, smaller and fainter (SwiftUI's `.secondary` of the label's ink).
    private static let centeredTruncatingStyle: NSParagraphStyle = {
        let s = NSMutableParagraphStyle(); s.alignment = .center; s.lineBreakMode = .byTruncatingTail; return s
    }()

    private func title(color: NSColor) -> NSAttributedString {
        let label = NSMutableAttributedString(string: text, attributes: [
            NSAttributedString.Key.foregroundColor: color,
            NSAttributedString.Key.font: labelFont,
            NSAttributedString.Key.paragraphStyle: Self.centeredTruncatingStyle,
        ])
        guard let hint else { return label }
        let caption = MacScreenType.caption
        label.append(NSAttributedString(string: " " + hint.glyph, attributes: [
            NSAttributedString.Key.foregroundColor: color.withAlphaComponent(color.alphaComponent * 0.5),
            NSAttributedString.Key.font: caption,
            NSAttributedString.Key.paragraphStyle: Self.centeredTruncatingStyle,
        ]))
        // The gap between the title and its key: `Metrics.space2`, not a space's width.
        let space: CGFloat
        if let cached = cachedSpaceWidth, cached.font == caption {
            space = cached.width
        } else {
            let measured = measureSpaceWidth(caption)
            cachedSpaceWidth = (caption, measured)
            space = measured
        }
        let kern: CGFloat = max(0, Metrics.space2 - space)
        label.addAttribute(NSAttributedString.Key.kern, value: NSNumber(value: Double(kern)),
                           range: NSRange(location: (text as NSString).length, length: 1))
        return label
    }
}

/// A menu's button: its glyph (and title) in an ink, no fill, the menu below
/// it on a click, Space or an accessibility press. The menu is made when it
/// opens, so its checkmarks are current.
@MainActor
final class MacScreenMenuButton: NSButton, MacScreenInked {
    var ink: KeyPath<MacScreenColors, NSColor> {
        didSet { if ink != oldValue { refresh() } }
    }
    var makeMenu: () -> NSMenu = { NSMenu() }
    private var label: String?
    private var colors = MacScreenColors()
    private(set) var cachedSymbolPointSize: CGFloat?
    private(set) var cachedTitleKey: (label: String?, font: NSFont, color: NSColor)?

    init(symbol: String, title: String? = nil, accessibilityTitle: String?, ink: KeyPath<MacScreenColors, NSColor> = \.secondary, id: String) {
        self.ink = ink
        label = title
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        isBordered = false
        bezelStyle = .regularSquare
        setButtonType(.momentaryChange)
        focusRingType = .none
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: accessibilityTitle)
        imagePosition = title == nil ? .imageOnly : .imageLeading
        imageHugsTitle = true
        target = self
        action = #selector(open)
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityRole(.menuButton)
        // nil: the symbol's own description, as SwiftUI read it.
        if let accessibilityTitle { setAccessibilityLabel(accessibilityTitle) }
        setAccessibilityIdentifier(id)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func apply(_ colors: MacScreenColors) {
        self.colors = colors
        refresh()
    }

    /// Draws the glyph and title at the type scale's size now.
    func reloadType() { refresh() }

    /// The button shows a word beside its glyph.
    var hasTitle: Bool { !(label ?? "").isEmpty }

    func retitle(_ title: String) {
        guard label != nil, title != label else { return }
        label = title
        setAccessibilityLabel(title)
        refresh()
    }

    private func refresh() {
        let color = colors[keyPath: ink]
        let bodyFont = MacScreenType.body
        let pointSize = bodyFont.pointSize
        let symbolChanged = cachedSymbolPointSize != pointSize
        if symbolChanged {
            cachedSymbolPointSize = pointSize
            symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .regular)
        }
        if contentTintColor != color { contentTintColor = color }
        let titleChanged = cachedTitleKey?.label != label || cachedTitleKey?.font != bodyFont || cachedTitleKey?.color != color
        let sizeChanged = symbolChanged || cachedTitleKey?.label != label || cachedTitleKey?.font != bodyFont
        if titleChanged {
            cachedTitleKey = (label, bodyFont, color)
            if let label {
                attributedTitle = NSAttributedString(string: label, attributes: [.foregroundColor: color, .font: bodyFont])
            } else if !title.isEmpty {
                title = ""
            }
        }
        if sizeChanged { invalidateIntrinsicContentSize() }
    }

    @objc private func open() {
        let menu = makeMenu()
        menu.appearance = effectiveAppearance
        menu.font = MacScreenType.body
        let gap = PopupPlacement.defaultGap
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: isFlipped ? bounds.height + gap : -gap), in: self)
    }
}

/// What a Mac Screen menu row runs (a person's choice); the row keeps it as its represented object.
final class MacScreenMenuAction: NSObject {
    private let run: () -> Void

    init(_ run: @escaping () -> Void) {
        self.run = run
        super.init()
    }

    @objc func choose(_ sender: Any?) {
        run()
    }
}

extension NSMenuItem {
    /// A Mac Screen menu row that runs `run` when chosen.
    static func macScreen(_ title: String, checked: Bool = false, run: @escaping () -> Void) -> NSMenuItem {
        let action = MacScreenMenuAction(run)
        let item = NSMenuItem(title: title, action: #selector(MacScreenMenuAction.choose(_:)), keyEquivalent: "")
        // The target is weak: the row holds its action.
        item.representedObject = action
        item.target = action
        item.state = checked ? .on : .off
        return item
    }
}
