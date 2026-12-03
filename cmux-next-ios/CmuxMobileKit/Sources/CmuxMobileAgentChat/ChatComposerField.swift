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
    static func dismantleUIView(_ view: ChatComposerTextView, coordinator: Coordinator) {
        if coordinator.parent.isFocused { coordinator.parent.isFocused = false }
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

        init(parent: ChatComposerField) { self.parent = parent }

        func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
            guard text == "\n", let view = textView as? ComposerReturnTextView else { return true }
            return view.returnShouldInsert(text)
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            (textView as? ComposerReturnTextView)?.updatePlaceholder()
            textView.invalidateIntrinsicContentSize()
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
}

final class ChatComposerTextView: ComposerReturnTextView {
    var focusWhenInWindow = false

    /// A finger is on a draft taller than the field (past `maxLines`) and scrolled below its top, so
    /// the drag is the draft's own scroll. Both swipe-down-to-dismiss paths (the bottom stack's drag and
    /// the dock's pan) read it and leave the keyboard up (Leo, 2026-11-23: "when i try to scroll in the
    /// composer in ios it [...] swipes the entire thing down instead of scrolling through the composer").
    /// A draft at its top, or one that fits, leaves the swipe to lower the keyboard (`ChatDraftDragClaim`).
    ///
    /// Set at touch-down, not at the text's pan `.began`: the hosts' pans and the SwiftUI drag see the
    /// same touch and can act before the text view's own pan begins, which the gesture suite caught
    /// (`GestureConflictUITests`, 3 of 7 red with a `.began` claim).
    @MainActor static var isScrollingDraft = false

    /// This field set `isScrollingDraft` for the touch on it. A field that leaves the window
    /// mid-touch (its chat replaced, its screen popped from outside) may never hear the touch end,
    /// so it gives the claim back there; otherwise swipe-down would keep the keyboard up until the
    /// next touch on a composer.
    private var holdsDraftClaim = false

    private lazy var touchDown = ChatDraftTouchObserver(owner: self)

    init() {
        super.init(policy: ComposerReturnPolicy(style: .chat, maxLines: ChatComposerField.maxLines))
        panGestureRecognizer.addTarget(self, action: #selector(draftPan(_:)))
        addGestureRecognizer(touchDown)
    }

    func touchLanded() {
        Self.isScrollingDraft = ChatDraftDragClaim.textOwnsDrag(
            contentHeight: contentSize.height, visibleHeight: bounds.height,
            offsetFromTop: contentOffset.y + adjustedContentInset.top)
        holdsDraftClaim = Self.isScrollingDraft
    }

    fileprivate func touchLifted() {
        // The draft's scroll outlives the touch's other recognizers: the claim lasts until it ends.
        if panGestureRecognizer.state != .began, panGestureRecognizer.state != .changed { releaseDraftClaim() }
    }

    @objc private func draftPan(_ pan: UIPanGestureRecognizer) {
        switch pan.state {
        case .ended, .cancelled, .failed:
            releaseDraftClaim()
        default:
            break
        }
    }

    private func releaseDraftClaim() {
        Self.isScrollingDraft = false
        holdsDraftClaim = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil, holdsDraftClaim { releaseDraftClaim() }
        guard window != nil, focusWhenInWindow else { return }
        focusWhenInWindow = false
        becomeFirstResponder()
    }
}
/// Hears every touch on the chat composer's text the moment it lands, before any host's pan moves,
/// without recognizing, preventing or delaying anything.
private final class ChatDraftTouchObserver: UIGestureRecognizer, UIGestureRecognizerDelegate {
    private weak var owner: ChatComposerTextView?

    init(owner: ChatComposerTextView) {
        self.owner = owner
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
        delegate = self
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        owner?.touchLanded()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        owner?.touchLifted()
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        owner?.touchLifted()
        state = .failed
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    func gestureRecognizer(_ g: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif
