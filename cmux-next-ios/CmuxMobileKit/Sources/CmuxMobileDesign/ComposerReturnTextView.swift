#if os(iOS)
import UIKit

/// A composer's growing text view that follows a `ComposerReturnPolicy`:
/// hardware Return, Shift-Return and Option-Return are key commands (each
/// decided by the policy), and the on-screen keyboard's Return reaches the
/// delegate as a "\n" insertion, which `returnShouldInsert(_:)` decides.
/// While text is being composed (marked text, as in Japanese or Chinese
/// input), Return belongs to the input method and the commands step aside.
/// Shows a placeholder while empty.
///
/// Its height follows `ComposerFieldHeight` (`fittingSize(proposedWidth:)`):
/// it grows a line at a time up to the policy's `maxLines`, then scrolls
/// inside. Scrolling stays on at every height, so the text is always clipped
/// to the field and the caret line kept inside it; while the text fits, the
/// view is held at its top, so a stale offset from a frame that had not grown
/// yet never shows. Nothing here toggles a property that changes the view's
/// measured size, so measuring it never feeds back into another layout.
open class ComposerReturnTextView: UITextView {
    public var returnPolicy: ComposerReturnPolicy
    /// Called when Return should send the draft.
    public var onSend: (() -> Void)?
    /// Whether the edit menu offers New Line (for a composer whose Return sends).
    public var offersNewLineMenuItem = false
    /// Set by a composer that takes attachments: the edit menu's Paste and
    /// Command-V hand it a copied image or file instead of pasting text (a
    /// plain text view offers no Paste for an image at all). The paste is the
    /// person's own action, so reading the pasteboard then asks nothing.
    public var onPasteAttachments: (() -> Void)?

    private let placeholderLabel = UILabel()
    /// Set while this view inserts its own line break, so the delegate's
    /// Return check lets it through.
    public private(set) var insertingLineBreak = false

    public init(policy: ComposerReturnPolicy) {
        returnPolicy = policy
        let stack = Self.textKit1Stack()
        ownedTextStorage = stack?.storage
        super.init(frame: .zero, textContainer: stack?.container)
        isScrollEnabled = true
        alwaysBounceVertical = false
        showsHorizontalScrollIndicator = false
        // A long draft scrolls inside the field with no scroll bar: the
        // field's rounded edge already shows where the text is cut.
        showsVerticalScrollIndicator = false
        placeholderLabel.font = .preferredFont(forTextStyle: .body)
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = .tertiaryLabel
        placeholderLabel.numberOfLines = 1
        placeholderLabel.isAccessibilityElement = false
        addSubview(placeholderLabel)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: Text system

    /// The view's text storage, held here: a text view made with its own container keeps
    /// the container, the container only points back at its layout manager, and the layout
    /// manager at its storage, so nothing else keeps the storage alive.
    private let ownedTextStorage: NSTextStorage?

    /// TextKit 1 with noncontiguous layout: the text storage, layout manager and container
    /// a composer (and its measuring probes) is made with.
    ///
    /// TextKit 2 lays a paragraph out and draws it as one layout fragment, so a key typed
    /// into a 10,000-character draft with no line break laid out and drew all 10,000
    /// characters (70-100 ms per key, in stacks of `NSTextLayoutFragment _layout`,
    /// `CTTypesetterCreateWithAttributedStringAndOptions` and `_UITextLayoutFragmentView
    /// drawRect` with no composer code on them; Leo, 2026-11-24: "for really lo gb text
    /// messages actually, it lags"; ComposerTypingLagUITests' one-paragraph cells).
    /// TextKit 1 lays lines out from the edit on, only as far as the field shows
    /// (`allowsNonContiguousLayout`), and draws only the lines that changed.
    /// Nil (TextKit 2, the system's default) under `-cmux-mobile-composer-textkit2`, the
    /// bench's other side.
    static func textKit1Stack() -> (storage: NSTextStorage, container: NSTextContainer)? {
        #if DEBUG
        if usesTextKit2 { return nil }
        #endif
        let storage = NSTextStorage()
        let manager = NSLayoutManager()
        manager.allowsNonContiguousLayout = true
        storage.addLayoutManager(manager)
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        manager.addTextContainer(container)
        return (storage, container)
    }

    #if DEBUG
    /// `-cmux-mobile-composer-textkit2`: composers on TextKit 2, as before
    /// (ComposerTypingLagUITests' `testLongTextMatrixTextKit2`).
    public static let usesTextKit2 = CommandLine.arguments.contains("-cmux-mobile-composer-textkit2")
    #endif

    /// A plain text view on the composer's text system, for measuring: a probe on another
    /// text system lays lines out to other heights than the field it measures.
    final class Probe: UITextView {
        private let ownedTextStorage: NSTextStorage?

        init() {
            let stack = ComposerReturnTextView.textKit1Stack()
            ownedTextStorage = stack?.storage
            super.init(frame: .zero, textContainer: stack?.container)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
    }

    public var placeholder: String = "" {
        didSet {
            placeholderLabel.text = placeholder
            updatePlaceholder()
        }
    }

    override open var text: String! {
        didSet { updatePlaceholder() }
    }

    // MARK: Height

    /// The height rule for this view's font, insets and `maxLines`.
    public var fieldHeight: ComposerFieldHeight {
        ComposerFieldHeight(lineHeight: Self.laidOutLineHeight(font ?? .preferredFont(forTextStyle: .body)),
                            verticalInset: textContainerInset.top + textContainerInset.bottom,
                            maxLines: returnPolicy.maxLines)
    }

    /// One line's height as a text view lays it out in `font`. It is taller
    /// than `font.lineHeight` (22 pt against 20.3 for the 17 pt body), so a
    /// maximum computed from the font cut the sixth line in half and
    /// scrolled a draft that fit. Measured once per font.
    private static var lineHeights: [UIFont: CGFloat] = [:]

    private static func laidOutLineHeight(_ font: UIFont) -> CGFloat {
        if let height = lineHeights[font] { return height }
        let probe = Probe()
        probe.font = font
        probe.textContainerInset = .zero
        probe.textContainer.lineFragmentPadding = 0
        probe.isScrollEnabled = false
        probe.text = "Xg\nXg"
        let two = probe.sizeThatFits(CGSize(width: 1_000, height: CGFloat.greatestFiniteMagnitude)).height
        probe.text = "Xg"
        let one = probe.sizeThatFits(CGSize(width: 1_000, height: CGFloat.greatestFiniteMagnitude)).height
        // The pitch between lines, not the first line's own extent.
        let height = two - one > 0 ? two - one : max(one, font.lineHeight)
        lineHeights[font] = height
        return height
    }

    /// The text's own height at `width` (all of it, however tall).
    public func contentHeight(width: CGFloat) -> CGFloat {
        sizeThatFits(CGSize(width: max(width, 1), height: .greatestFiniteMagnitude)).height
    }

    /// The field's size for a proposed width (SwiftUI's `sizeThatFits`):
    /// as wide as offered, as tall as `fieldHeight` says for the text.
    public func fittingSize(proposedWidth: CGFloat?) -> CGSize {
        let width = proposedWidth ?? (bounds.width > 0 ? bounds.width : 240)
        return CGSize(width: width, height: fieldHeight.height(contentHeight: contentHeight(width: width)))
    }

    /// Whether the text is taller than the field (it scrolls inside).
    public var textOverflows: Bool { contentSize.height > bounds.height + 0.5 }

    /// After an edit: a draft taller than the field keeps the caret line in
    /// view; one that fits stays at its top.
    public func followCaret() {
        if !textOverflows {
            pinToTop()
        } else if NSMaxRange(selectedRange) >= (text as NSString? ?? "").length {
            // Typing at the end: the field's bottom inset shows below the last
            // line, as it does at rest (scrollRangeToVisible stops at the
            // caret, leaving the line flush against the field's bottom edge).
            pinToBottom()
        } else {
            scrollRangeToVisible(selectedRange)
        }
    }

    private func pinToBottom() {
        let bottom = max(-adjustedContentInset.top, contentSize.height + adjustedContentInset.bottom - bounds.height)
        if contentOffset.y != bottom { contentOffset.y = bottom }
    }

    private func pinToTop() {
        let top = -adjustedContentInset.top
        if contentOffset.y != top { contentOffset.y = top }
    }

    override open func layoutSubviews() {
        super.layoutSubviews()
        if !textOverflows { pinToTop() }
        let width = max(0, bounds.width - textContainerInset.left - textContainerInset.right)
        let size = placeholderLabel.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        placeholderLabel.frame = CGRect(x: textContainerInset.left + textContainer.lineFragmentPadding, y: textContainerInset.top,
                                        width: width, height: size.height)
    }

    /// Follows a Dynamic Type change.
    public func refreshPlaceholderFont() {
        placeholderLabel.font = .preferredFont(forTextStyle: .body)
        setNeedsLayout()
    }

    public func updatePlaceholder() {
        placeholderLabel.isHidden = !(text ?? "").isEmpty
        accessibilityLabel = placeholder
    }

    // MARK: Return

    /// Asked by the delegate for a "\n" replacement (the on-screen keyboard's
    /// Return, or a hardware Return no key command took): true inserts it,
    /// false means it sent (or was refused).
    public func returnShouldInsert(_ replacement: String) -> Bool {
        guard replacement == "\n", !insertingLineBreak else { return true }
        switch returnPolicy.action(hardware: false) {
        case .newline:
            return true
        case .send:
            onSend?()
            return false
        }
    }

    /// Inserts a line break at the selection (Shift-Return, New Line).
    public func insertLineBreak() {
        insertingLineBreak = true
        defer { insertingLineBreak = false }
        insertText("\n")
        followCaret()
    }

    @objc private func hardwareReturn() { perform(returnPolicy.action(hardware: true)) }
    @objc private func hardwareShiftReturn() { perform(returnPolicy.action(hardware: true, shift: true)) }
    @objc private func hardwareOptionReturn() { perform(returnPolicy.action(hardware: true, option: true)) }

    private func perform(_ action: ComposerReturnAction) {
        switch action {
        case .newline: insertLineBreak()
        case .send: onSend?()
        }
    }

    override open var keyCommands: [UIKeyCommand]? {
        let commands = [
            UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(hardwareReturn)),
            UIKeyCommand(input: "\r", modifierFlags: .shift, action: #selector(hardwareShiftReturn)),
            UIKeyCommand(input: "\r", modifierFlags: .alternate, action: #selector(hardwareOptionReturn)),
        ]
        commands.forEach { $0.wantsPriorityOverSystemBehavior = true }
        return (super.keyCommands ?? []) + commands
    }

    override open func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(hardwareReturn), #selector(hardwareShiftReturn), #selector(hardwareOptionReturn):
            // Composing text: Return commits the candidate (the input method's).
            return isEditable && markedTextRange == nil
        case #selector(paste(_:)) where pastesAttachments:
            return isEditable
        default:
            return super.canPerformAction(action, withSender: sender)
        }
    }

    // MARK: Paste

    /// An image or a copied file leads the pasteboard, for a composer that
    /// takes attachments (`composerPastesAttachments`).
    private var pastesAttachments: Bool {
        onPasteAttachments != nil && UIPasteboard.general.composerPastesAttachments
    }

    override open func paste(_ sender: Any?) {
        if pastesAttachments, let onPasteAttachments {
            onPasteAttachments()
        } else {
            super.paste(sender)
        }
    }

    override open func buildMenu(with builder: any UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard offersNewLineMenuItem, isEditable else { return }
        let newLine = UIAction(title: String(localized: "New Line"), image: UIImage(systemName: "return")) { [weak self] _ in
            self?.insertLineBreak()
        }
        builder.insertChild(UIMenu(options: .displayInline, children: [newLine]), atStartOfMenu: .standardEdit)
    }
}
#endif
