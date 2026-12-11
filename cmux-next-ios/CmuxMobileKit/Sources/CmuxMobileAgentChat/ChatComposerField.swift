#if os(iOS)
import CmuxMobileDesign
import SwiftUI
import UIKit

/// The agent chat composer's text: a multi-line field that grows upward with
/// the draft up to `maxLines`, then scrolls (`ComposerFieldHeight`, shared
/// with the terminal composer). Return on the on-screen keyboard
/// starts a new line and the send button sends; on a hardware keyboard
/// Return sends and Shift-Return (or Option-Return) starts a new line
/// (`ComposerReturnStyle.chat`, as in the ChatGPT and Claude iPhone apps).
/// A UITextView, because a SwiftUI TextField decides Return by itself.
struct ChatComposerField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    /// A hardware Return: send the draft (the composer checks there is one).
    let onSend: () -> Void
    /// A copied image or file pasted into the field (edit menu Paste or
    /// Command-V): the composer attaches it.
    var onPasteAttachments: (() -> Void)?
    /// The field's own height changed with its text (a line typed, deleted or cleared), before
    /// SwiftUI lays the composer out on it (`chat.composerRide`).
    var onHeightChange: (() -> Void)?

    static let maxLines = ComposerFieldHeight.defaultMaxLines
    static let accessibilityIdentifier = "chat.composer.field"
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.chatFaceHidden) private var faceHidden

    func makeUIView(context: Context) -> ChatComposerTextView {
        let view = ChatComposerTextView()
        view.delegate = context.coordinator
        view.onSend = { [weak coordinator = context.coordinator] in coordinator?.parent.onSend() }
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textColor = .label
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        // Prompts are code-like: no autocorrect, no capitals (full verify D5).
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.returnKeyType = .default
        view.accessibilityIdentifier = Self.accessibilityIdentifier
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        view.text = text
        view.placeholder = placeholder
        markReadyIfShown()
        return view
    }

    func updateUIView(_ view: ChatComposerTextView, context: Context) {
        context.coordinator.parent = self
        markReadyIfShown()
        view.onPasteAttachments = onPasteAttachments == nil ? nil : { [weak coordinator = context.coordinator] in
            coordinator?.parent.onPasteAttachments?()
        }
        if context.coordinator.lastTypeSize != dynamicTypeSize {
            context.coordinator.lastTypeSize = dynamicTypeSize
            view.font = .preferredFont(forTextStyle: .body)
            view.refreshPlaceholderFont()
            view.invalidateIntrinsicContentSize()
        }
        if view.text != text {
            view.text = text
            view.invalidateIntrinsicContentSize()
            context.coordinator.noteHeight(of: view)
        }
        if view.placeholder != placeholder { view.placeholder = placeholder }
        // Focus follows the binding both ways; the change waits for the
        // current update (a responder change inside it re-enters SwiftUI), and
        // reads the binding again when it runs (a later tap or send wins).
        if isFocused != view.isFirstResponder {
            Task { @MainActor [weak view, weak coordinator = context.coordinator] in
                guard let view, let focus = coordinator?.parent.isFocused else { return }
                if focus, !view.isFirstResponder {
                    // A field built for this focus (the capsule expanding) takes it once in its window.
                    if view.window == nil { view.focusWhenInWindow = true } else { view.becomeFirstResponder() }
                } else if !focus {
                    view.focusWhenInWindow = false
                    if view.isFirstResponder { view.resignFirstResponder() }
                }
            }
        }
    }

    /// Launch to chat open: the frame that first shows a composer (LaunchMarks), not one built
    /// on a terminal's chat face parked out of sight (`chatFaceHidden`); a face swap updates it.
    private func markReadyIfShown() {
        guard !faceHidden else { return }
        LaunchMarks.shared.markNextFrame("chat_composer_ready")
    }

    /// A field torn down while focused (the permission bar replaced it) leaves no focus behind.
    /// The focus is cleared after the teardown: SwiftUI dismantles the field while it tears down
    /// the view that owns the focus state (New Task closing), and writing that state then aborts
    /// the app on iOS 26.
    static func dismantleUIView(_ view: ChatComposerTextView, coordinator: Coordinator) {
        guard coordinator.parent.isFocused else { return }
        let focus = coordinator.parent.$isFocused
        Task { @MainActor in if focus.wrappedValue { focus.wrappedValue = false } }
    }

    /// Grows a line at a time up to `maxLines`, then scrolls inside
    /// (`ComposerFieldHeight`); measuring changes nothing on the view.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatComposerTextView, context: Context) -> CGSize? {
        uiView.fittingSize(proposedWidth: proposal.width)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: ChatComposerField
        var lastTypeSize: DynamicTypeSize?
        private var lastFitHeight: CGFloat?

        init(parent: ChatComposerField) { self.parent = parent }

        /// Says a change of the height the field asks for (`onHeightChange`); the first measure says nothing.
        func noteHeight(of view: ComposerReturnTextView) {
            guard view.bounds.width > 0 else { return }
            let height = view.fittingSize(proposedWidth: view.bounds.width).height
            defer { lastFitHeight = height }
            if let last = lastFitHeight, abs(last - height) > 0.5 { parent.onHeightChange?() }
        }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", let view = textView as? ComposerReturnTextView else { return true }
            return view.returnShouldInsert(text)
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            (textView as? ComposerReturnTextView)?.updatePlaceholder()
            textView.invalidateIntrinsicContentSize()
            if let view = textView as? ComposerReturnTextView { noteHeight(of: view) }
            (textView as? ComposerReturnTextView)?.followCaret()
        }

        func textViewDidBeginEditing(_ textView: UITextView) { if !parent.isFocused { parent.isFocused = true } }
        func textViewDidEndEditing(_ textView: UITextView) { if parent.isFocused { parent.isFocused = false } }
    }
}

/// The chat field: takes a focus asked for before it had a window once it gets one.
extension EnvironmentValues {
    /// The chat is built but not shown: a terminal tab's chat face parked at zero opacity
    /// behind its terminal (`TerminalChatPair`).
    @Entry public var chatFaceHidden = false
    /// The chat's page is built but not the one the person looks at: a tab page beside the active
    /// one, or the active one while the tab grid, a swipe or a menu is over it.
    @Entry public var chatPageAway = false
}

final class ChatComposerTextView: ComposerReturnTextView {
    var focusWhenInWindow = false

    init() {
        super.init(policy: ComposerReturnPolicy(style: .chat, maxLines: ChatComposerField.maxLines))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard window != nil, focusWhenInWindow else { return }
        focusWhenInWindow = false
        becomeFirstResponder()
    }
}
#endif
