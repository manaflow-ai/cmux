import AppKit
import CmuxNextDesign

/// A scrolling column of rows (``HomeChiefPickerRows``), with one line in its place when a search matches nothing.
final class HomeChiefPickerList: NSView {
    let rows = HomeChiefPickerRows()
    private let scrollView = NSScrollView()
    private let empty = ChromeLabel(wrappingLabelWithString: "")

    override init(frame: NSRect) {
        super.init(frame: frame)
        scrollView.drawsBackground = false
        scrollView.contentView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = rows
        addSubview(scrollView)
        empty.isSelectable = false
        empty.alignment = .center
        empty.maximumNumberOfLines = 2
        empty.font = .systemFont(ofSize: TypeScale.Base.detail)
        empty.isHidden = true
        addSubview(empty)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    /// Shows `rows`; with none, `emptyText` in their place.
    func setRows(_ rows: [HomeChiefPickerRow], emptyText: String? = nil) {
        self.rows.setRows(rows)
        empty.stringValue = emptyText ?? ""
        empty.isHidden = !rows.isEmpty || emptyText == nil
        needsLayout = true
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        rows.applyInk(ink)
        empty.textColor = ink.secondary
    }

    /// Moves the highlight and keeps it in sight. Not animated: the keys repeat.
    func move(_ delta: Int) {
        rows.move(delta)
        reveal()
    }

    func reveal() {
        guard let frame = rows.highlightedFrame else { return }
        rows.scrollToVisible(frame.insetBy(dx: 0, dy: -rows.metrics.inset))
    }

    override func layout() {
        super.layout()
        scrollView.frame = bounds
        let height = rows.fittingHeight
        let frame = CGRect(x: 0, y: 0, width: scrollView.contentSize.width, height: height)
        if rows.frame != frame { rows.frame = frame }
        let size = empty.size(forWidth: max(0, bounds.width - 32))
        empty.frame = CGRect(x: 16, y: 20, width: max(0, bounds.width - 32), height: ceil(size.height))
    }
}

/// The picker's search field: a borderless text field after a magnifier (or a harness's mark), in a quiet inset
/// capsule or bare, with no focus ring. The arrow keys, Tab, Return and Esc go to the picker (`onCommand`), which
/// keeps the keyboard in the field while its highlight moves: a letter typed at any time searches.
final class HomeChiefPickerSearchField: NSView, NSTextFieldDelegate {
    enum Command { case up, down, left, right, tab, backtab, enter, escape }

    var onChange: (String) -> Void = { _ in }
    /// True when the picker took the key.
    var onCommand: (Command) -> Bool = { _ in false }
    let field = NSTextField()
    private let glyph = NSImageView()
    private let mark = HomeChiefHarnessMark()
    private var ink = HomeChiefOnboardingInk.dark
    /// A harness whose mark leads the field in the magnifier's place (the pill's own mark, where the pill was).
    var leadingMark: String? {
        didSet {
            mark.harness = leadingMark
            mark.isHidden = leadingMark == nil
            glyph.isHidden = leadingMark != nil
            needsLayout = true
        }
    }
    /// Whether the field sits in its own inset shape; false leaves it bare on the surface.
    var drawsInset = true { didSet { paint() } }
    var cornerRadius: CGFloat = 8 { didSet { layer?.cornerRadius = cornerRadius } } // radius-allow: set by each layout, concentric with its surface
    var leadingPad: CGFloat = 10 { didSet { needsLayout = true } }
    var markSide: CGFloat = 15 { didSet { mark.side = markSide; needsLayout = true } }
    /// The Left and Right arrows go to the picker even with text in the field (the keyboard is in a group beside
    /// the list); false leaves them to the caret while there is text to move in.
    var arrowsLeaveText = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        layer?.cornerRadius = cornerRadius
        glyph.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 11, weight: TypeScale.regular))
        glyph.imageScaling = .scaleProportionallyUpOrDown
        glyph.setAccessibilityElement(false)
        addSubview(glyph)
        mark.isHidden = true
        mark.side = markSide
        addSubview(mark)
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.font = .systemFont(ofSize: TypeScale.Base.body)
        field.delegate = self
        field.setAccessibilityLabel(HomeChiefOnboardingStrings.search)
        addSubview(field)
    }

    required init?(coder: NSCoder) { nil }

    nonisolated override var isFlipped: Bool { true }

    var stringValue: String {
        get { field.stringValue }
        set {
            guard field.stringValue != newValue else { return }
            field.stringValue = newValue
            // A seeded letter leaves the caret after it, as if it had been typed in the field.
            field.currentEditor()?.selectedRange = NSRange(location: (newValue as NSString).length, length: 0)
        }
    }

    func applyInk(_ ink: HomeChiefOnboardingInk) { // theme-scoped
        self.ink = ink
        paint()
    }

    private func paint() {
        layer?.backgroundColor = (drawsInset ? ink.insetStrong : .clear).cgColor
        glyph.contentTintColor = ink.secondary
        mark.applyInk(ink.text, dark: ink.isDark)
        field.textColor = ink.text
        field.placeholderAttributedString = NSAttributedString(string: HomeChiefOnboardingStrings.search, attributes: [
            .foregroundColor: ink.secondary, .font: field.font ?? NSFont.systemFont(ofSize: TypeScale.Base.body),
        ])
    }

    override func layout() {
        super.layout()
        let mid = bounds.height / 2
        let side = leadingMark == nil ? 14 : markSide
        let lead = CGRect(x: leadingPad, y: (mid - side / 2).rounded(), width: side, height: side)
        glyph.frame = lead
        mark.frame = lead
        let x = lead.maxX + 7
        let height = ceil(field.intrinsicContentSize.height)
        field.frame = CGRect(x: x, y: ((bounds.height - height) / 2).rounded(), width: max(0, bounds.width - x - 10), height: height)
    }

    /// A click anywhere in the shape puts the caret in the field.
    override func mouseDown(with event: NSEvent) {
        _ = FocusRoute(.person, "Meet Chief: a click in the picker's search field").moveKeyboard(in: window, to: field)
    }

    func controlTextDidChange(_ obj: Notification) { onChange(field.stringValue) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveUp(_:)): return onCommand(.up)
        case #selector(NSResponder.moveDown(_:)): return onCommand(.down)
        case #selector(NSResponder.insertNewline(_:)): return onCommand(.enter)
        case #selector(NSResponder.cancelOperation(_:)): return onCommand(.escape)
        case #selector(NSResponder.insertTab(_:)): return onCommand(.tab)
        case #selector(NSResponder.insertBacktab(_:)): return onCommand(.backtab)
        // The caret keeps the arrows while there is text to move in and the keyboard is in the list.
        case #selector(NSResponder.moveLeft(_:)): return (field.stringValue.isEmpty || arrowsLeaveText) && onCommand(.left)
        case #selector(NSResponder.moveRight(_:)): return (field.stringValue.isEmpty || arrowsLeaveText) && onCommand(.right)
        default: return false
        }
    }
}
