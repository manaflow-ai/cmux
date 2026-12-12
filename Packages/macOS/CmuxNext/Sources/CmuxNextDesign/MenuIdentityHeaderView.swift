public import AppKit

/// The name-and-colors header of a right-click menu (Chrome's tab-group menu): a name field over a
/// row of color swatches, on the menu's row grid (MenuMetrics). The swatch row spans the column of
/// the separators and the rows' icons, its rings included; the field's box reaches 1 pt past that
/// column on each side, its text 5 pt in (Lucas 2026-11-24, picked in a lab). Each part is one row
/// high, so the header keeps the rows' padding. The app's
/// `MenuIdentityHeader` builds it from a menu's rename and color rows.
public final class MenuIdentityHeaderView: NSView, ThemedMenuItemView {
    public let field: MenuNameField?
    public let strip: MenuSwatchStrip?
    /// Concentric layout metrics when hosted inside a ``GlassMenu`` (where the list already pads
    /// the card's top edge by `boxInset` and draws hover pills with `boxInset` and `boxRadius`).
    public struct GlassMenuLayout: Equatable, Sendable {
        public let boxInset: CGFloat
        public let boxRadius: CGFloat
        public let contentInset: CGFloat

        public init(boxInset: CGFloat, boxRadius: CGFloat, contentInset: CGFloat = MenuMetrics.separatorInset) {
            self.boxInset = boxInset
            self.boxRadius = boxRadius
            self.contentInset = contentInset
        }
    }

    /// Set by ``GlassMenuListView`` so the rename box is concentric with the menu card's outer corners.
    public var glassMenuLayout: GlassMenuLayout? {
        didSet {
            guard glassMenuLayout != oldValue else { return }
            layoutParts()
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }
    /// Whether this header is laid out inside a ``GlassMenu``.
    public var usesGlassMenuInsets: Bool { glassMenuLayout != nil }
    /// Closes the hosting ``GlassMenu`` when the field commits/cancels or a swatch is picked.
    public var onCloseMenu: (() -> Void)? {
        didSet {
            field?.onCloseMenu = onCloseMenu
            strip?.onCloseMenu = onCloseMenu
        }
    }
    /// Arrow Up (-1) or Down (+1) out of the name field into the hosting ``GlassMenu``'s rows.
    public var onArrowOut: ((Int) -> Void)? {
        didSet { field?.onArrowOut = onArrowOut }
    }
    /// Called when the name field takes focus so a hosting ``GlassMenu`` clears any row highlight.
    public var onFocusField: (() -> Void)? {
        didSet { field?.onFocusField = onFocusField }
    }
    /// `top`: the field's box as far from the menu's top edge as from its sides, 15 pt (the menu's own
    /// 5 pt, then 10). `gap`: the swatches 14 pt under the box.
    static let top: CGFloat = 10, glassTop: CGFloat = 6, fieldHeight: CGFloat = 24, gap: CGFloat = 9, minimumWidth: CGFloat = 240
    /// The content column's distance from both edges: where the native separators and icons are.
    /// AppKit draws a native row 1 pt in from a row view's frame (the menu's border; measured on
    /// macOS 26: separators 16 pt from the window's edge), so the grid's inset gets that point too.
    static let nativeRowOffset: CGFloat = 1
    static var inset: CGFloat { MenuMetrics.separatorInset + nativeRowOffset }
    /// The field's box: 1 pt past the column on each side, with its own corner radius.
    static var boxInset: CGFloat { inset - 1 }
    static let boxRadius: CGFloat = 6
    /// The field's text as far into the box as a row's highlight sits from the menu's edge.
    static var boxTextInset: CGFloat { MenuMetrics.highlightInset }

    private var activeTop: CGFloat {
        guard glassMenuLayout != nil else { return Self.top }
        // GlassMenuListView already starts the header at `verticalPadding` (= boxInset), so a field
        // box at y = 0 sits equidistant from the card's top, leading, and trailing edges.
        return field == nil ? Self.glassTop : 0
    }
    private var activeInset: CGFloat { glassMenuLayout?.contentInset ?? Self.inset }
    private var activeBoxInset: CGFloat { glassMenuLayout?.boxInset ?? Self.boxInset }
    private var activeBoxRadius: CGFloat { glassMenuLayout?.boxRadius ?? Self.boxRadius }
    private var activeBoxTextInset: CGFloat {
        guard let glass = glassMenuLayout else { return Self.boxTextInset }
        return max(Self.boxTextInset, glass.contentInset - glass.boxInset)
    }
    private var preferredWidth: CGFloat { max(Self.minimumWidth, 2 * activeInset + (strip?.naturalWidth ?? 0)) }
    private var preferredHeight: CGFloat {
        activeTop + (field == nil ? 0 : Self.fieldHeight + Self.gap) + (strip == nil ? 0 : MenuSwatchStrip.height) + (glassMenuLayout != nil ? 4 : 0)
    }

    public override var intrinsicContentSize: NSSize { NSSize(width: preferredWidth, height: preferredHeight) }
    public override var fittingSize: NSSize { intrinsicContentSize }

    public init(field: MenuNameField?, strip: MenuSwatchStrip?) {
        self.field = field
        self.strip = strip
        let height = Self.top + (field == nil ? 0 : Self.fieldHeight + Self.gap) + (strip == nil ? 0 : MenuSwatchStrip.height)
        let width = max(Self.minimumWidth, 2 * Self.inset + (strip?.naturalWidth ?? 0))
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        // The menu widens the header to its widest row.
        autoresizingMask = .width
        if let field { addSubview(field) }
        if let strip { addSubview(strip) }
        layoutParts()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    public func adoptMenuScope(_ scope: ThemeScope) { strip?.adoptMenuScope(scope) }

    /// A click on the box's padding, outside the text, goes to the field as a click on its text would
    /// (after an arrow moved focus to the rows, the whole box takes it back).
    public override func mouseDown(with event: NSEvent) {
        guard let field, let window, fieldBox.contains(convert(event.locationInWindow, from: nil)) else { return super.mouseDown(with: event) }
        FocusRoute(.person, "a click on the menu's name field box").moveKeyboard(in: window, to: field)
    }

    /// The field's box: a faint fill in the label's ink, so it reads in a light or dark menu.
    public override func draw(_ dirtyRect: NSRect) {
        guard field != nil else { return }
        performWithTheme {
            Palette.textPrimary.withAlphaComponent(0.07).setFill()
            NSBezierPath(roundedRect: fieldBox, xRadius: activeBoxRadius, yRadius: activeBoxRadius).fill()
        }
    }

    public override func layout() {
        super.layout()
        layoutParts()
    }

    /// The field's box in the header's bounds: a row high, `activeBoxInset` from the sides, under `activeTop`.
    public var fieldBox: NSRect {
        NSRect(x: activeBoxInset, y: bounds.height - activeTop - Self.fieldHeight,
               width: bounds.width - 2 * activeBoxInset, height: Self.fieldHeight)
    }

    private func layoutParts() {
        // Top down in a flipped sense: the field first, the swatches under it.
        var y = bounds.height - activeTop
        if let field {
            let box = fieldBox
            // The text `activeBoxTextInset` into the box; the field one line high, centered in the box.
            let height = ceil(field.intrinsicContentSize.height)
            let x = box.minX + activeBoxTextInset - field.textPadding
            field.frame = NSRect(x: x, y: box.minY + floor((box.height - height) / 2), width: box.maxX - activeBoxTextInset - x, height: height)
            y = box.minY - Self.gap
        }
        strip?.frame = NSRect(x: activeInset, y: y - MenuSwatchStrip.height, width: bounds.width - 2 * activeInset, height: MenuSwatchStrip.height)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let field else { return }
        if window == nil {
            field.menuClosed(by: NSApp.currentEvent)
        } else {
            field.reset()
            // Typing goes to the name at once, as in Chrome; the caret starts at its end (`becomeFirstResponder`).
            window?.makeFirstResponder(field)
        }
    }
}

/// The name field: commits a changed, non-empty name once per opening.
public final class MenuNameField: NSTextField, NSTextFieldDelegate {
    private let original: String
    private let onRename: (String) -> Void
    private var done = false
    /// Closes a hosting ``GlassMenu`` instead of AppKit menu tracking when set.
    public var onCloseMenu: (() -> Void)?
    /// Arrow Up (-1) or Down (+1) out of the field into a hosting ``GlassMenu``'s rows.
    public var onArrowOut: ((Int) -> Void)?
    /// Called when the field becomes first responder.
    public var onFocusField: (() -> Void)?

    /// Edits with a ``MenuFieldEditor``: ⌘A, ⌘C, ⌘V, ⌘X and ⌘Z work in the open menu (#71459).
    public override class var cellClass: AnyClass? {
        get { MenuEditingTextFieldCell.self }
        set {}
    }

    public init(name: String, placeholder: String, onRename: @escaping (String) -> Void) {
        original = name
        self.onRename = onRename
        super.init(frame: .zero)
        stringValue = name
        placeholderString = placeholder
        font = .menuFont(ofSize: NSFont.systemFontSize)
        // The header draws the box (concentric with the menu's corners); the field is the text alone.
        isBezeled = false
        isBordered = false
        drawsBackground = false
        // The field has focus for as long as the menu is open, so a ring says nothing, and it would
        // stick out past the box. The caret and selection show focus.
        focusRingType = .none
        lineBreakMode = .byTruncatingTail
        cell?.isScrollable = true
        delegate = self
        setAccessibilityLabel(placeholder)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    /// The field editor that takes over while the name is edited paints its own background, which
    /// covered the header's box with a darker band; it draws none here, so the box shows through.
    /// The caret goes to the end of the name, not the whole name selected (Lucas 2026-11-27), so a
    /// keystroke adds to the name; a click still puts the caret where it lands.
    public override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became, let editor = currentEditor() as? NSTextView {
            editor.drawsBackground = false
            editor.selectedRange = NSRange(location: (editor.string as NSString).length, length: 0)
            onFocusField?()
        }
        return became
    }

    /// How far in from its frame the cell draws the text (AppKit's padding for a borderless field).
    public var textPadding: CGFloat {
        cell?.drawingRect(forBounds: NSRect(x: 0, y: 0, width: 100, height: 24)).minX ?? 0
    }

    /// A new opening of the menu: the original name, not yet committed.
    public func reset() {
        done = false
        stringValue = original
    }

    /// Renames once when the name changed and is not blank.
    public func commit() {
        guard !done else { return }
        done = true
        let name = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != original else { return }
        onRename(name)
    }

    /// The menu closed on `event`: a changed name is kept, as Chrome keeps it, unless Escape closed
    /// it. The menu takes Escape before the field editor sees it, so `cancelOperation` never runs.
    public func menuClosed(by event: NSEvent?) {
        if let event, event.type == .keyDown, event.keyCode == Self.escapeKeyCode {
            done = true
            return
        }
        commit()
    }

    private static let escapeKeyCode: UInt16 = 53

    public func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            commit()
            closeMenu()
            return true
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            // The arrows leave the field for the menu's rows (the name typed so far is kept); the
            // same press then moves the menu's highlight.
            if let onArrowOut {
                onArrowOut(selector == #selector(NSResponder.moveDown(_:)) ? 1 : -1)
                return true
            }
            // Only once the field let go, so the press can't come back here.
            if let window, window.makeFirstResponder(nil), let event = NSApp.currentEvent, event.type == .keyDown { window.sendEvent(event) }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            // Escape puts the name back and closes the menu, as Escape on any menu does.
            stringValue = original
            done = true
            closeMenu()
            return true
        default:
            return false
        }
    }

    private func closeMenu() {
        if let onCloseMenu { return onCloseMenu() }
        var menu = enclosingMenuItem?.menu
        while let parent = menu?.supermenu { menu = parent }
        menu?.cancelTracking()
    }
}
