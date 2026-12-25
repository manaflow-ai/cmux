#if os(iOS)
public import UIKit

/// Every composer's text view: a long draft scrolls inside the field, and no scroll indicator ever
/// shows, empty or full, focused or not, growing or scrolled at the tallest field. The field's
/// rounded edge already shows where the text is cut (as in Messages).
///
/// Both indicator switches read false and ignore a later `true`, and a flash does nothing, so no
/// subclass or caller can turn one back on. Chief's field turned the vertical one on whenever its
/// text measured taller than the view, which an empty field did by 0.8 pt at the Medium text size
/// (TextKit lays a line out at a whole point; the field is sized from the font's fractional line
/// height), and the bar showed in the empty, focused Chief composer (T129). Used by Chief's and New
/// Message's field (`ConversationComposerView`), its message edit field, and through
/// `ComposerReturnTextView` the agent chat's and the terminal's composers.
open class ComposerScrollingTextView: UITextView {
    override public init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        super.showsVerticalScrollIndicator = false
        super.showsHorizontalScrollIndicator = false
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override open var showsVerticalScrollIndicator: Bool {
        get { false }
        set { super.showsVerticalScrollIndicator = false }
    }

    override open var showsHorizontalScrollIndicator: Bool {
        get { false }
        set { super.showsHorizontalScrollIndicator = false }
    }

    override open func flashScrollIndicators() {}
}
#endif
