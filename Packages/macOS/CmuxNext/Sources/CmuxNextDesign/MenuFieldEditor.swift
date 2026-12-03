public import AppKit
import CmuxNextCompat

/// The field editor of a text field inside a menu: it runs ⌘A, ⌘C, ⌘V, ⌘X, ⌘Z and ⇧⌘Z itself
/// (`NSTextView.performMenuEditShortcut(_:)`). While a menu tracks, the main menu's Edit items can't take them, and the
/// window's own field editor drops a Command key (manaflow-ai/cmux#71459). Outside a menu it keys as
/// the stock field editor does.
public final class MenuFieldEditor: NSTextView {
    /// Convenience init so `NSTextView` builds the full text system via `init(frame:)` while every
    /// designated initializer (`init(frame:)`, `init(frame:textContainer:)`) stays implemented and
    /// sets `isFieldEditor = true` (manaflow-ai/cmux#71504, #72356).
    public convenience init() {
        self.init(frame: .zero)
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isFieldEditor = true
    }

    public override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        isFieldEditor = true
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError() }

    public override func keyDown(with event: NSEvent) {
        if performMenuEditShortcut(event) { return }
        super.keyDown(with: event)
    }

    public override func performKeyEquivalent(with event: NSEvent) -> Bool {
        performMenuEditShortcut(event) || super.performKeyEquivalent(with: event)
    }
}

/// A text field cell whose field shows inside a menu item edits with a ``MenuFieldEditor``; anywhere
/// else it takes the window's field editor, as a stock cell does. Every text field that can sit in a
/// menu (`MenuNameField`, `ThemedTextField`) uses it.
open class MenuEditingTextFieldCell: NSTextFieldCell {
    private lazy var menuEditor = MenuFieldEditor()

    open override func fieldEditor(for controlView: NSView) -> NSTextView? {
        controlView.enclosingMenuItem == nil ? super.fieldEditor(for: controlView) : menuEditor
    }
}

/// ``MenuEditingTextFieldCell`` for a search field (the device menu's search).
open class MenuEditingSearchFieldCell: NSSearchFieldCell {
    private lazy var menuEditor = MenuFieldEditor()

    open override func fieldEditor(for controlView: NSView) -> NSTextView? {
        controlView.enclosingMenuItem == nil ? super.fieldEditor(for: controlView) : menuEditor
    }
}

/// A search field that can sit in a menu item and keeps the standard edit shortcuts there.
// lint:allow namespace-type: an instantiable NSSearchField subclass (init(frame:) inherited); only its cell class differs
public final class MenuSearchField: NSSearchField {
    public override class var cellClass: AnyClass? {
        get { MenuEditingSearchFieldCell.self }
        set {}
    }
}
