import AppKit
import CmuxNextDesign

/// The message box: plain text with a placeholder while empty. Escape closes the composer instead of
/// completing a word; Tab and Shift-Tab leave it (the overlay's Tab cycle holds controls); Command-Return sends.
final class FeedbackMessageTextView: NSTextView {
    var onEdit: (() -> Void)?
    var onCancel: (() -> Void)?
    var onSubmit: (() -> Void)?
    /// Tab (false) or Shift-Tab (true).
    var onTab: ((Bool) -> Void)?
    /// Drawn in the text's place while the message is empty.
    var placeholder = "" { didSet { needsDisplay = true } }
    var placeholderColor: NSColor = .placeholderTextColor { didSet { needsDisplay = true } }

    override func insertTab(_ sender: Any?) { onTab?(false) }
    override func insertBacktab(_ sender: Any?) { onTab?(true) }
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
        onEdit?()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, [36, 76].contains(event.keyCode), window?.firstResponder === self {
            onSubmit?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let padding = textContainer?.lineFragmentPadding ?? 0
        let origin = NSPoint(x: textContainerInset.width + padding, y: textContainerInset.height)
        let width = bounds.width - origin.x * 2
        let attributes: [NSAttributedString.Key: Any] = [.font: font ?? Typography.body, .foregroundColor: placeholderColor]
        (placeholder as NSString).draw(with: NSRect(x: origin.x, y: origin.y, width: max(width, 1), height: bounds.height),
                                       options: [.usesLineFragmentOrigin], attributes: attributes)
    }
}
