import AppKit
import CmuxNextDesign
import CmuxNextIcons

/// Find in page as Chrome 156 draws it in a browser pane (chrome/browser/ui/views/find_bar_view.cc; measured on
/// Chrome 156.0.8078.80, lane R reference `B-findbar*`, 2x): a 370 x 52 toast that hangs from the omnibox's
/// trailing end over the toolbar's bottom edge (``BrowserPageBars``), with the field, the "1/3" count, a divider,
/// Previous, Next and Close. No match-case toggle and no magnifier: Chrome has neither.
///
/// Keys: typing finds as you type, Return finds the next match, Shift-Return the previous one, Escape closes;
/// Cmd-G and Shift-Cmd-G step from anywhere in the pane (``BrowserChromeCommand``).
final class FindBarView: NSView, FindFieldOwner {
    /// Chrome's numbers, in points (the reference is 2x: px / 2).
    enum Chrome {
        /// The toast's size: find_bar_view.cc's 30-character field at the Mac text size; measured 370 x 52.
        static let width: CGFloat = 370
        static let height: CGFloat = 52
        /// `ShapeContextTokens::kFindBarViewRadius` = kSmall.
        static let cornerRadius: CGFloat = 8 // radius-allow: Chrome's find bar corner (kFindBarViewRadius)
        /// `BubbleBorder` elevation: `GetCornerRadiusMetric(Emphasis::kHigh)`.
        static let elevation: CGFloat = 8
        /// The toast's right edge past the omnibox's right edge (measured 6 px).
        static let trailingOutset: CGFloat = 3
        /// The field's text starts here (INSETS_TOAST 16 less the item margin 8, plus the margin).
        static let fieldLeading: CGFloat = 16
        /// The field and the count: the Mac textfield font, 13 pt; the field's text is medium.
        static let fontSize: CGFloat = 13
        /// The count's trailing edge to the divider (measured 35 px).
        static let countToDivider: CGFloat = 17.5
        /// The divider: 1 x 32 (`DISTANCE_CONTROL_VERTICAL_TEXT_PADDING` 10 above and below), 125 pt from the right.
        static let dividerHeight: CGFloat = 32
        static let dividerTrailing: CGFloat = 124
        /// The buttons: a 20 pt glyph in a 28 pt circle, 36 apart, the last one's center 26 from the right.
        static let buttonSize: CGFloat = 28
        static let iconSize: CGFloat = 20
        static let buttonPitch: CGFloat = 36
        static let lastButtonCenterTrailing: CGFloat = 26
        /// `DeriveDefaultIconColor`: the text colour at 0xB3; disabled at a further `kDisabledControlAlpha` 0x61.
        static let iconAlpha: CGFloat = CGFloat(0xB3) / 255
        static let disabledAlpha: CGFloat = CGFloat(0x61) / 255
    }

    var onClose: (() -> Void)?
    weak var tab: (any BrowserTab)?

    private let surface = ChromeBubbleSurfaceView()
    let field = ThemedTextField()
    private let countLabel = ChromeLabel(labelWithString: "")
    private let divider = NSView()
    let previousButton: ChromeFindButton
    let nextButton: ChromeFindButton
    let closeButton: ChromeFindButton
    private var findTask: Task<Void, Never>?

    override init(frame: NSRect) {
        previousButton = ChromeFindButton(icon: .browserFindPrevious, label: Strings.findPrevious, id: "previous")
        nextButton = ChromeFindButton(icon: .browserFindNext, label: Strings.findNext, id: "next")
        closeButton = ChromeFindButton(icon: .browserToolbarClose, label: Strings.findDone, id: "close")
        super.init(frame: frame)
        translatesAutoresizingMaskIntoConstraints = false
        surface.cornerRadius = Chrome.cornerRadius
        surface.elevation = Chrome.elevation
        surface.fill = { BrowserMaterial.current.findBarBackground.nsColor }
        addSubview(surface)

        field.setAccessibilityLabel(Strings.findPlaceholder)
        field.setAccessibilityIdentifier("cmux.browser.find.field")
        field.isBordered = false
        field.drawsBackground = false
        field.fill = { .clear }
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.lineBreakMode = .byClipping
        field.font = Typography.system(.default, size: Chrome.fontSize, weight: .medium)
        field.delegate = self
        addSubview(field)

        countLabel.font = Typography.system(.default, size: Chrome.fontSize, weight: .regular)
        countLabel.alignment = .right
        countLabel.setAccessibilityIdentifier("cmux.browser.find.count")
        addSubview(countLabel)

        divider.wantsLayer = true
        addSubview(divider)

        for (button, action) in [(previousButton, #selector(findPrevious)), (nextButton, #selector(findNext)),
                                 (closeButton, #selector(close))] {
            button.target = self
            button.action = action
            addSubview(button)
        }

        let width = widthAnchor.constraint(equalToConstant: Chrome.width)
        // A narrow pane narrows the field; the buttons keep their place at the right.
        width.priority = NSLayoutConstraint.Priority(740)
        NSLayoutConstraint.activate([width, heightAnchor.constraint(equalToConstant: Chrome.height)])
        showCount("", canStep: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isFlipped: Bool { true }

    // MARK: State

    /// The field's text. Setting it does not search.
    var query: String {
        get { field.stringValue }
        set { if field.stringValue != newValue { field.stringValue = newValue } }
    }

    /// The count as it reads ("1/3", "0/0", or empty while there is no query).
    var countText: String { countLabel.stringValue }

    /// Gives the field the keyboard with its text selected (Chrome selects a recovered query), then finds it again.
    func focus() {
        window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
        if !query.isEmpty { run(.forward) }
    }

    @objc func findNext() { run(.forward) }
    @objc func findPrevious() { run(.backward) }

    @objc func close() {
        findTask?.cancel()
        tab?.clearFind()
        onClose?()
    }

    /// Types `text` into the field as the user would (tests, automation).
    func simulateTyping(_ text: String) {
        field.stringValue = text
        run(.forward)
    }

    private func run(_ direction: BrowserFindDirection) {
        findTask?.cancel()
        guard let tab else { return }
        let text = query
        // Chrome's find bar has no match-case option: it always ignores case.
        findTask = Task { [weak self] in
            let result = await tab.find(text, direction: direction, caseSensitive: false)
            guard !Task.isCancelled else { return }
            self?.show(result, for: text)
        }
    }

    /// Chrome's count (`IDS_FIND_IN_PAGE_COUNT`, "$1/$2"): "0/0" when nothing matches, steps only with a match.
    private func show(_ result: BrowserFindResult, for text: String) {
        if text.isEmpty {
            showCount("", canStep: false)
        } else if !result.matchFound {
            showCount(Self.count(0, of: 0), canStep: false)
        } else if let count = result.matchCount {
            showCount(Self.count(result.currentIndex ?? 0, of: count), canStep: true)
        } else {
            showCount("", canStep: true)
        }
    }

    static func count(_ index: Int, of total: Int) -> String { "\(index.formatted())/\(total.formatted())" }

    private func showCount(_ text: String, canStep: Bool) {
        if countLabel.stringValue != text {
            countLabel.stringValue = text
            needsLayout = true
        }
        for button in [previousButton, nextButton] where button.isEnabled != canStep { button.isEnabled = canStep }
    }

    // MARK: Layout

    override func layout() {
        super.layout()
        surface.frame = bounds
        let midY = bounds.midY
        let right = bounds.maxX
        for (index, button) in [closeButton, nextButton, previousButton].enumerated() {
            let center = right - Chrome.lastButtonCenterTrailing - CGFloat(index) * Chrome.buttonPitch
            button.frame = CGRect(x: center - Chrome.buttonSize / 2, y: midY - Chrome.buttonSize / 2,
                                  width: Chrome.buttonSize, height: Chrome.buttonSize)
        }
        let dividerX = right - Chrome.dividerTrailing - 1
        divider.frame = CGRect(x: dividerX, y: midY - Chrome.dividerHeight / 2, width: 1, height: Chrome.dividerHeight)
        let countSize = countLabel.intrinsicContentSize
        let countMaxX = dividerX - Chrome.countToDivider
        let countWidth = max(0, ceil(countSize.width))
        countLabel.frame = CGRect(x: countMaxX - countWidth, y: (midY - countSize.height / 2).rounded(),
                                  width: countWidth, height: ceil(countSize.height))
        let fieldHeight = ceil(field.intrinsicContentSize.height)
        let fieldMaxX = (countWidth > 0 ? countLabel.frame.minX : countMaxX) - Chrome.fieldLeading / 2
        field.frame = CGRect(x: Chrome.fieldLeading - 2, y: (midY - fieldHeight / 2).rounded(),
                             width: max(0, fieldMaxX - Chrome.fieldLeading + 2), height: fieldHeight)
    }

    // MARK: Theme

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
            let material = BrowserMaterial.current
            field.textColor = material.onSurface.nsColor
            countLabel.textColor = material.onSurfaceSubtle.nsColor
            divider.layer?.backgroundColor = material.divider.cgColor
        }
        surface.applyColors()
        for button in [previousButton, nextButton, closeButton] { button.applyColors() }
    }
}

extension FindBarView: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        run(.forward)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        handleFieldCommand(selector, shift: NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
    }

    /// The field's Return (next), Shift-Return (previous) and Escape (close); false for any other command.
    func handleFieldCommand(_ selector: Selector, shift: Bool) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): shift ? findPrevious() : findNext()
        case #selector(NSResponder.cancelOperation(_:)): close()
        default: return false
        }
        return true
    }
}

/// One of the find bar's image buttons (`views::ImageButton` with Chrome's circular ink drop): a 20 pt glyph in the
/// text colour at 0xB3, a full circle of the button under the pointer and while pressed.
final class ChromeFindButton: ClickableButton {
    private let icon: IconName
    private var hovering = false {
        didSet { if hovering != oldValue { applyColors() } }
    }
    private var tracking: NSTrackingArea?

    init(icon: IconName, label: String, id: String) {
        self.icon = icon
        super.init(frame: .zero)
        image = .icon(icon, size: FindBarView.Chrome.iconSize)
        imagePosition = .imageOnly
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = FindBarView.Chrome.buttonSize / 2 // radius-allow: Chrome's circular ink drop (Emphasis kMaximum)
        themedToolTip = label
        setAccessibilityLabel(label)
        setAccessibilityIdentifier("cmux.browser.find.\(id)")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override var isEnabled: Bool {
        didSet { applyColors() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        applyColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        applyColors()
    }

    func applyColors() {
        performWithTheme {
            let material = BrowserMaterial.current
            let alpha = FindBarView.Chrome.iconAlpha * (isEnabled ? 1 : FindBarView.Chrome.disabledAlpha)
            contentTintColor = material.onSurface.nsColor.withAlphaComponent(alpha)
            let pressed = isHighlighted && isEnabled
            let fill: NSColor? = pressed ? material.toolbarInkDropRipple.nsColor
                : (hovering && isEnabled ? material.toolbarInkDropHover.nsColor : nil)
            layer?.backgroundColor = fill?.cgColor
        }
    }
}
