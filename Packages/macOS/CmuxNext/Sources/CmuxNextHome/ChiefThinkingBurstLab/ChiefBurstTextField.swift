import AppKit
import SwiftUI

struct BurstNSTextViewField: NSViewRepresentable {
    @Binding var text: String
    let onSubmit: () -> Void
    /// The height the text needs, from one line to `maxHeight`; called only when it changes.
    let onHeight: (CGFloat) -> Void

    static let lineHeight: CGFloat = 21
    static let maxHeight: CGFloat = 72

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = false
        scrollView.hasHorizontalScroller = false
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.focusRingType = .none

        let textView = BurstInputTextView()
        textView.delegate = context.coordinator
        textView.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.submit()
        }
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.focusRingType = .none
        textView.font = NSFont.systemFont(ofSize: 13.5, weight: .regular)
        textView.textColor = .labelColor
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.textContainer?.lineFragmentPadding = 4
        textView.textContainer?.widthTracksTextView = true
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.setAccessibilityLabel("Message Chief")

        scrollView.documentView = textView
        context.coordinator.textView = textView

        DispatchQueue.main.async {
            textView.window?.makeFirstResponder(textView)
        }
        return scrollView
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let textView = nsView.documentView as? BurstInputTextView else { return }
        if textView.string != text {
            textView.string = text
            // Set from outside (Reset): the height follows after this view update.
            DispatchQueue.main.async { [weak coordinator = context.coordinator] in
                coordinator?.reportHeight()
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: BurstNSTextViewField
        weak var textView: BurstInputTextView?
        private var reportedHeight = BurstNSTextViewField.lineHeight

        init(parent: BurstNSTextViewField) {
            self.parent = parent
        }

        func reportHeight() {
            guard let textView, let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            layoutManager.ensureLayout(for: container)
            let used = ceil(layoutManager.usedRect(for: container).height) + textView.textContainerInset.height * 2
            let height = min(BurstNSTextViewField.maxHeight, max(BurstNSTextViewField.lineHeight, used))
            guard height != reportedHeight else { return }
            reportedHeight = height
            parent.onHeight(height)
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            if parent.text != textView.string {
                parent.text = textView.string
            }
            reportHeight()
        }

        func submit() {
            parent.onSubmit()
            guard let textView else { return }
            // Cleared here, in the key event itself: the next keystroke starts a new message.
            textView.string = ""
            reportHeight()
            if textView.window?.firstResponder !== textView {
                textView.window?.makeFirstResponder(textView)
            }
        }
    }
}

final class BurstInputTextView: NSTextView {
    var onSubmit: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if isReturn, !flags.contains(.shift), !flags.contains(.option), !hasMarkedText() {
            onSubmit?()
            return
        }
        super.keyDown(with: event)
    }
}
