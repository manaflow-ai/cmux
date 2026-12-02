public import AppKit
public import CmuxNextDesign

/// Chrome 156's dialog controls on macOS, measured on lane R's `B-star-bubble` (2x): the pill buttons, the boxed text
/// field and the combobox of the bookmark bubble. Each reads ``ChromeBubbleColors`` in its own theme scope.
public enum ChromeBubbleMetrics {
    /// A dialog button: 36 tall, fully round, its title 13 pt medium with 16 on each side.
    public static let buttonHeight: CGFloat = 36
    public static let buttonPadding: CGFloat = 16
    /// The gap between two dialog buttons.
    public static let buttonGap: CGFloat = 8
    /// A text field or combobox: 36 tall, radius 8, text 13 pt inset 10.
    public static let fieldHeight: CGFloat = 36
    public static let fieldRadius: CGFloat = 8
    public static let fieldTextInset: CGFloat = 10
    /// A bubble's corners (`kDialogRadius`).
    public static let bubbleRadius: CGFloat = 12
    public static let fontSize: CGFloat = 13
    /// A bubble title (headline: 16 pt medium).
    public static let titleSize: CGFloat = 16

    @MainActor public static var font: NSFont { Typography.system(.default, size: fontSize, weight: .regular) }
    @MainActor public static var mediumFont: NSFont { Typography.system(.default, size: fontSize, weight: .medium) }
    @MainActor public static var titleFont: NSFont { Typography.system(.default, size: titleSize, weight: .medium) }
}

/// A Chrome dialog button (`MdTextButton`): `.tonal` (Remove: tonal container) or `.filled` (Done: primary).
public final class ChromePillButton: ClickableButton {
    public enum Style { case tonal, filled }

    public let style: Style
    private var hovering = false {
        didSet { if hovering != oldValue { applyColors() } }
    }
    private var tracking: NSTrackingArea?

    public init(title: String, style: Style, identifier: String) {
        self.style = style
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        wantsLayer = true
        layer?.cornerCurve = .circular
        setAccessibilityLabel(title)
        setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The title's width plus Chrome's padding.
    public var naturalWidth: CGFloat {
        ceil((title as NSString).size(withAttributes: [.font: ChromeBubbleMetrics.mediumFont]).width) + ChromeBubbleMetrics.buttonPadding * 2
    }

    public override func layout() {
        super.layout()
        layer?.cornerRadius = bounds.height / 2 // radius-allow: Chrome's pill dialog button (kButtonRadius Full)
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    public override func mouseEntered(with event: NSEvent) { hovering = true }
    public override func mouseExited(with event: NSEvent) { hovering = false }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func highlight(_ flag: Bool) {
        super.highlight(flag)
        applyColors()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    public func applyColors() {
        performWithTheme {
            let colors = ChromeBubbleColors.current
            let material = BrowserMaterial.current
            let (fill, ink) = style == .filled ? (colors.primary, colors.onPrimary) : (colors.tonalContainer, colors.onTonalContainer)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            attributedTitle = NSAttributedString(string: title, attributes: [
                .font: ChromeBubbleMetrics.mediumFont, .foregroundColor: ink, .paragraphStyle: paragraph,
            ])
            // The hover and press ink drop over the fill (Chrome's state layers on a button).
            let wash: NSColor? = isHighlighted ? material.toolbarInkDropRipple.nsColor : (hovering ? material.toolbarInkDropHover.nsColor : nil)
            layer?.backgroundColor = (wash.map { fill.blended(withFraction: $0.alphaComponent, of: ink) ?? fill } ?? fill).cgColor
        }
    }
}

/// Chrome's boxed text field: a 1 pt neutral outline, radius 8, and while it edits a 2 pt focus ring centred on the
/// outline (it reaches 1 pt outside the box: measured, the focused Name box spans 59..97 for a 60..96 field).
public final class ChromeFieldBox: NSView, NSTextFieldDelegate {
    public let field = ChromeBubbleTextField()
    private let ring = CAShapeLayer()
    /// Return in the field.
    public var onSubmit: () -> Void = {}
    /// The text changed (typing).
    public var onChange: (String) -> Void = { _ in }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = ChromeBubbleMetrics.fieldRadius // radius-allow: Chrome's textfield corner (kTextfieldRadius)
        layer?.cornerCurve = .circular
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.lineBreakMode = .byClipping
        field.font = ChromeBubbleMetrics.font
        field.delegate = self
        field.onFocusChange = { [weak self] _ in self?.applyColors() }
        addSubview(field)
        layer?.masksToBounds = false
        ring.fillColor = nil
        ring.lineWidth = 2
        layer?.addSublayer(ring)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }

    public var isEditing: Bool { field.currentEditor() != nil }

    public override func layout() {
        super.layout()
        let height = ceil(field.intrinsicContentSize.height)
        let inset = ChromeBubbleMetrics.fieldTextInset - 2 // the cell's own 2 pt text inset
        field.frame = CGRect(x: inset, y: ((bounds.height - height) / 2).rounded(), width: max(0, bounds.width - inset * 2), height: height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.frame = bounds
        ring.path = CGPath(roundedRect: bounds, cornerWidth: ChromeBubbleMetrics.fieldRadius, cornerHeight: ChromeBubbleMetrics.fieldRadius,
                           transform: nil)
        CATransaction.commit()
    }

    public override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    public func applyColors() {
        performWithTheme {
            let colors = ChromeBubbleColors.current
            field.textColor = colors.onSurface
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer?.borderWidth = isEditing ? 0 : 1
            layer?.borderColor = colors.fieldBorder.cgColor
            ring.strokeColor = colors.fieldFocusRing.cgColor
            ring.isHidden = !isEditing
            CATransaction.commit()
        }
    }

    public func controlTextDidChange(_ notification: Notification) { onChange(field.stringValue) }

    public func controlTextDidEndEditing(_ notification: Notification) { applyColors() }

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(NSResponder.insertNewline(_:)) else { return false }
        onChange(field.stringValue)
        onSubmit()
        return true
    }
}

/// The field inside a ``ChromeFieldBox``: reports when it takes and gives up the keyboard, so the box draws its ring.
public final class ChromeBubbleTextField: NSTextField {
    var onFocusChange: (Bool) -> Void = { _ in }

    public override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        if took { onFocusChange(true) }
        return took
    }
}

/// Chrome's combobox (the bookmark bubble's Folder): the box of a text field with the chosen title and a drop arrow;
/// a click, Space or Down opens its menu under it.
public final class ChromeComboBox: NSControl {
    public struct Choice {
        public let title: String
        public let indent: Int
        public init(title: String, indent: Int = 0) {
            self.title = title
            self.indent = indent
        }
    }

    public var choices: [Choice] = [] { didSet { needsDisplay = true } }
    /// The chosen row (an index into ``choices``).
    public var selectedIndex = 0 { didSet { needsDisplay = true } }
    /// Extra rows after a separator (Chrome's "Choose another folder…"), each with its action.
    public var extraRows: [(title: String, run: () -> Void)] = []
    /// A row of ``choices`` was chosen.
    public var onChoose: (Int) -> Void = { _ in }
    private var focused = false {
        didSet { if focused != oldValue { needsDisplay = true } }
    }

    public init(identifier: String) {
        super.init(frame: .zero)
        setAccessibilityElement(true)
        setAccessibilityIdentifier(identifier)
        setAccessibilityRole(.popUpButton)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    public override var isFlipped: Bool { true }
    public override var acceptsFirstResponder: Bool { true }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func becomeFirstResponder() -> Bool {
        focused = true
        return true
    }

    public override func resignFirstResponder() -> Bool {
        focused = false
        return true
    }

    public var selectedTitle: String { choices.indices.contains(selectedIndex) ? choices[selectedIndex].title : "" }

    public override func accessibilityValue() -> Any? { selectedTitle }

    public override func mouseDown(with event: NSEvent) { openMenu() }

    public override func keyDown(with event: NSEvent) {
        // Space and Down open the menu (a macOS pop-up button's keys; Return is the bubble's default button).
        if event.charactersIgnoringModifiers == " " || event.keyCode == 125 { openMenu() } else { super.keyDown(with: event) }
    }

    public override func accessibilityPerformPress() -> Bool {
        openMenu()
        return true
    }

    /// The menu of choices under the box, the chosen row checked.
    public func makeMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (index, choice) in choices.enumerated() {
            let item = NSMenuItem(title: choice.title, action: #selector(chose(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            item.indentationLevel = min(choice.indent, 15)
            item.state = index == selectedIndex ? .on : .off
            menu.addItem(item)
        }
        if !extraRows.isEmpty { menu.addItem(.separator()) }
        for (index, row) in extraRows.enumerated() {
            let item = NSMenuItem(title: row.title, action: #selector(choseExtra(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            menu.addItem(item)
        }
        return menu
    }

    private func openMenu() {
        let menu = makeMenu().themeRows(in: themeScope.fullStrength)
        menu.minimumWidth = bounds.width
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: bounds.height + 2), in: self)
    }

    @objc private func chose(_ item: NSMenuItem) {
        selectedIndex = item.tag
        onChoose(item.tag)
    }

    @objc private func choseExtra(_ item: NSMenuItem) {
        guard extraRows.indices.contains(item.tag) else { return }
        extraRows[item.tag].run()
    }

    public override func draw(_ dirtyRect: NSRect) {
        performWithTheme {
            let colors = ChromeBubbleColors.current
            let ring = focused ? 2.0 : 1.0
            let box = NSBezierPath(roundedRect: bounds.insetBy(dx: ring / 2, dy: ring / 2), xRadius: ChromeBubbleMetrics.fieldRadius,
                                   yRadius: ChromeBubbleMetrics.fieldRadius)
            box.lineWidth = ring
            (focused ? colors.fieldFocusRing : colors.fieldBorder).setStroke()
            box.stroke()
            let font = ChromeBubbleMetrics.font
            let text = NSAttributedString(string: selectedTitle, attributes: [.font: font, .foregroundColor: colors.onSurface])
            let height = ceil(text.size().height)
            let arrowRight = bounds.maxX - 15
            text.draw(with: CGRect(x: ChromeBubbleMetrics.fieldTextInset + 1, y: ((bounds.height - height) / 2).rounded(),
                                   width: max(0, arrowRight - 6 - ChromeBubbleMetrics.fieldTextInset - 8), height: height),
                      options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            // kMenuDropArrowIcon: a 5 x 3.5 triangle, its centre 17.75 in from the right edge (measured).
            let mid = CGPoint(x: bounds.maxX - 17.75, y: bounds.midY)
            let arrow = NSBezierPath()
            arrow.move(to: CGPoint(x: mid.x - 2.5, y: mid.y - 1.75))
            arrow.line(to: CGPoint(x: mid.x + 2.5, y: mid.y - 1.75))
            arrow.line(to: CGPoint(x: mid.x, y: mid.y + 2))
            arrow.close()
            colors.onSurface.setFill()
            arrow.fill()
        }
    }
}
