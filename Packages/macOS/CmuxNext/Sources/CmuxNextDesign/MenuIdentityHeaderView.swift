public import AppKit

/// The name-and-colors header of a right-click menu (Chrome's tab-group menu): a name field, then
/// (the workspace menu's) a description field, over a row of color swatches, on the menu's row grid (MenuMetrics). The swatch row spans the column of
/// the separators and the rows' icons, its rings included; the field's box reaches 1 pt past that
/// column on each side, its text 5 pt in (Lucas 2026-11-24, picked in a lab). Each part is one row
/// high, so the header keeps the rows' padding. The app's
/// `MenuIdentityHeader` builds it from a menu's rename and color rows.
public final class MenuIdentityHeaderView: NSView, ThemedMenuItemView {
    public let field: MenuNameField?
    /// The description field under the name field (the workspace menu's), in its own box.
    public let descriptionField: MenuNameField?
    public let strip: MenuSwatchStrip?
    /// `top`: the field's box as far from the menu's top edge as from its sides, 15 pt (the menu's own
    /// 5 pt, then 10). `gap`: the swatches 14 pt under the box.
    static let top: CGFloat = 10, fieldHeight: CGFloat = 24, gap: CGFloat = 9, minimumWidth: CGFloat = 240
    /// Between the name's box and the description's: their boxes read as two fields, not one.
    static let fieldSpacing: CGFloat = 6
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

    public init(field: MenuNameField?, descriptionField: MenuNameField? = nil, strip: MenuSwatchStrip?) {
        self.field = field
        self.descriptionField = descriptionField
        self.strip = strip
        let count = CGFloat([field, descriptionField].compactMap { $0 }.count)
        let fieldsHeight = count == 0 ? 0 : count * Self.fieldHeight + (count - 1) * Self.fieldSpacing + Self.gap
        let height = Self.top + fieldsHeight + (strip == nil ? 0 : MenuSwatchStrip.height)
        let width = max(Self.minimumWidth, 2 * Self.inset + (strip?.naturalWidth ?? 0))
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        // The menu widens the header to its widest row.
        autoresizingMask = .width
        for field in fields { addSubview(field) }
        if let strip { addSubview(strip) }
        layoutParts()
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    public func adoptMenuScope(_ scope: ThemeScope) { strip?.adoptMenuScope(scope) }

    /// The fields, top down: the name, then the description.
    public var fields: [MenuNameField] { [field, descriptionField].compactMap { $0 } }

    /// A click on a box's padding, outside the text, goes to its field as a click on its text would
    /// (after an arrow moved focus to the rows, the whole box takes it back).
    public override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let window, let index = fields.indices.first(where: { box(at: $0).contains(point) }) else { return super.mouseDown(with: event) }
        FocusRoute(.person, "a click on the menu's name or description field box").moveKeyboard(in: window, to: fields[index])
    }

    /// Tab and Shift-Tab move between the name and the description, as in a form.
    func focus(after field: MenuNameField, forward: Bool) {
        let all = fields
        guard all.count > 1, let window, let index = all.firstIndex(where: { $0 === field }) else { return }
        let next = all[(index + (forward ? 1 : all.count - 1)) % all.count]
        FocusRoute(.person, "Tab between the menu's name and description fields").moveKeyboard(in: window, to: next)
    }

    /// The fields' boxes: a faint fill in the label's ink, so it reads in a light or dark menu.
    public override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.07).setFill()
        for index in fields.indices {
            NSBezierPath(roundedRect: box(at: index), xRadius: Self.boxRadius, yRadius: Self.boxRadius).fill()
        }
    }

    public override func layout() {
        super.layout()
        layoutParts()
    }

    /// The first field's box in the header's bounds: a row high, `boxInset` from the sides, under `top`.
    public var fieldBox: NSRect { box(at: 0) }

    /// The box of field `index` (`fields`), `fieldSpacing` under the one above it.
    public func box(at index: Int) -> NSRect {
        NSRect(x: Self.boxInset, y: bounds.height - Self.top - Self.fieldHeight - CGFloat(index) * (Self.fieldHeight + Self.fieldSpacing),
               width: bounds.width - 2 * Self.boxInset, height: Self.fieldHeight)
    }

    private func layoutParts() {
        // Top down in a flipped sense: the fields first, the swatches under them.
        var y = bounds.height - Self.top
        for (index, field) in fields.enumerated() {
            let box = box(at: index)
            // The text `boxTextInset` into the box; the field one line high, centered in the box.
            let height = ceil(field.intrinsicContentSize.height)
            let x = box.minX + Self.boxTextInset - field.textPadding
            field.frame = NSRect(x: x, y: box.minY + floor((box.height - height) / 2), width: box.maxX - Self.boxTextInset - x, height: height)
            y = box.minY - Self.gap
        }
        strip?.frame = NSRect(x: Self.inset, y: y - MenuSwatchStrip.height, width: bounds.width - 2 * Self.inset, height: MenuSwatchStrip.height)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let first = fields.first else { return }
        if window == nil {
            for field in fields { field.menuClosed(by: NSApp.currentEvent) }
        } else {
            fields.forEach { $0.reset() }
            // Typing goes to the name at once, as in Chrome; the caret starts at its end (`becomeFirstResponder`).
            window?.makeFirstResponder(first)
        }
    }
}

/// The name field: commits a changed, non-empty name once per opening. The description field is one
/// too, whose emptied text commits as well (it clears the description).
public final class MenuNameField: NSTextField, NSTextFieldDelegate {
    private let original: String
    private let allowsEmpty: Bool
    private let onRename: (String) -> Void
    private var done = false

    /// Edits with a ``MenuFieldEditor``: ⌘A, ⌘C, ⌘V, ⌘X and ⌘Z work in the open menu (#71459).
    public override class var cellClass: AnyClass? {
        get { MenuEditingTextFieldCell.self }
        set {}
    }

    /// `allowsEmpty`: a text emptied from one that was not commits "" (the description field).
    public init(name: String, placeholder: String, allowsEmpty: Bool = false, onRename: @escaping (String) -> Void) {
        original = name
        self.allowsEmpty = allowsEmpty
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

    /// Renames once when the name changed and is not blank (with `allowsEmpty`, blank too).
    public func commit() {
        guard !done else { return }
        done = true
        let name = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard allowsEmpty || !name.isEmpty, name != original.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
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
        case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)):
            // Tab goes to the header's other field; with one field it does nothing (no tab in a name).
            (superview as? MenuIdentityHeaderView)?.focus(after: self, forward: selector == #selector(NSResponder.insertTab(_:)))
            return true
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
            // The arrows leave the field for the menu's rows (the name typed so far is kept); the
            // same press then moves the menu's highlight.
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
        var menu = enclosingMenuItem?.menu
        while let parent = menu?.supermenu { menu = parent }
        menu?.cancelTracking()
    }
}
