#if os(iOS)
import CmuxSpinner
import CmuxMobileDesign
import CmuxMobileModel
import Combine
import SwiftUI
import UIKit

private let feedbackTheme = CmuxMobileTheme.standard

/// Owned by the Settings root, so scrolling a row offscreen or searching cannot
/// lose the draft, start a second send, or detach the request from its status.
@MainActor @Observable
final class FeedbackDraft {
    struct Submission: Identifiable {
        let id = UUID()
        let email: String
        let message: String
    }

    enum Status { case idle, sent, failed }

    var message = "" { didSet { if status != .idle { status = .idle } } }
    var replyEmail = "" { didSet { if status != .idle { status = .idle } } }
    private(set) var pending: Submission?
    private(set) var status = Status.idle

    static func isValid(message: String, email: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.utf16.count <= FeedbackClient.messageLimit && FeedbackClient.isValidEmail(email)
    }

    func enqueue(email: String) {
        guard pending == nil, Self.isValid(message: message, email: email) else { return }
        status = .idle
        pending = Submission(email: email, message: message)
    }

    func submit(_ request: Submission, client: FeedbackClient = FeedbackClient()) async {
        guard pending?.id == request.id else { return }
        #if DEBUG && targetEnvironment(simulator)
        // Exercise the actual client with a controlled response, never email a UI-test draft.
        let mode = ProcessInfo.processInfo.environment["CMUX_MOBILE_FEEDBACK_DEMO"]
        if mode == "sending" { return } // Keep the fixture pending until the test closes the app.
        let client = mode == nil ? client : FeedbackClient(transport: { request in
            guard let url = request.url, let response = HTTPURLResponse(
                url: url, statusCode: mode == "success" ? 200 : 503, httpVersion: nil, headerFields: nil
            ) else { throw FeedbackSubmissionError.invalidResponse }
            return (Data(#"{"ok":true}"#.utf8), response)
        })
        #endif
        defer { if pending?.id == request.id { pending = nil } }
        do {
            try await client.submit(email: request.email, message: request.message)
            guard !Task.isCancelled, pending?.id == request.id, message == request.message else { return }
            message = ""
            status = .sent
            feedbackTheme.haptics.success()
        } catch {
            guard !Task.isCancelled, pending?.id == request.id else { return }
            status = .failed
            feedbackTheme.haptics.error()
        }
    }
}

struct FeedbackComposer: View {
    @Binding var message: String
    @Binding var replyEmail: String
    let email: String?
    let sending: Bool
    let result: FeedbackDraft.Status
    let enqueue: (String) -> Void
    let reveal: () -> Void
    @State private var focused = false
    @FocusState private var editingEmail: Bool

    private var accountEmail: String? {
        guard let email = email?.trimmingCharacters(in: .whitespacesAndNewlines),
              FeedbackClient.isValidEmail(email) else { return nil }
        return email
    }

    private var replyTo: String { accountEmail ?? replyEmail.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var canSend: Bool { !sending && FeedbackDraft.isValid(message: message, email: replyTo) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if accountEmail == nil {
                TextField(FeedbackStrings.replyEmail, text: $replyEmail)
                    .disabled(sending)
                    .focused($editingEmail)
                    .textContentType(.emailAddress)
                    .keyboardType(.emailAddress)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(feedbackTheme.colors.fill.color, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityIdentifier("settings.feedback.email")
            }

            VStack(alignment: .leading, spacing: 0) {
                FeedbackComposerField(text: $message, placeholder: FeedbackStrings.placeholder,
                                      isFocused: $focused, onSend: send)
                    .disabled(sending)
                    .padding(.horizontal, FeedbackMetrics.textInset)
                    .padding(.top, FeedbackMetrics.textTop)
                    .padding(.bottom, FeedbackMetrics.textBottom)

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if sending {
                        CmuxSpinner(tint: feedbackTheme.colors.label2.color, role: .inline)
                            .controlSize(.small)
                            .accessibilityLabel(FeedbackStrings.sending)
                    }
                    sendButton
                }
                .padding(.horizontal, FeedbackMetrics.edge)
                .padding(.bottom, FeedbackMetrics.edge)
            }
            .frame(minHeight: FeedbackMetrics.draftHeight, alignment: .bottom)
            .fixedSize(horizontal: false, vertical: true)
            // The inset around the text and the empty space beside the arrow
            // are part of the field. Leave text selection and the button to UIKit.
            .background {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { if !sending { focused = true } }
                    .accessibilityHidden(true)
            }
            .cmuxMobileGlassEffect(.regular, in: RoundedRectangle(cornerRadius: FeedbackMetrics.cardRadius, style: .continuous))

            status
                .padding(.horizontal, FeedbackMetrics.textInset)
        }
        // List follows the caret alone. Keep the whole row, including the arrow,
        // visible when the keyboard changes the viewport or the draft grows.
        .onChange(of: focused || editingEmail) { _, editing in
            if editing { reveal() }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
            if focused || editingEmail { reveal() }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { old, new in
            if focused && new > old { reveal() }
        }
    }

    private var sendButton: some View {
        Button(action: send) {
            Image(systemName: "arrow.up")
                .font(.system(size: FeedbackMetrics.arrowSize, weight: .medium))
                .foregroundStyle(canSend ? Color.cmuxMobileOnAccent : Color(uiColor: .tertiaryLabel))
                .frame(width: FeedbackMetrics.sendCircle, height: FeedbackMetrics.sendCircle)
                .cmuxMobilePressBackground(canSend ? Color.cmuxMobileAccent : Color.cmuxMobileFill, in: .circle)
                .padding((FeedbackMetrics.target - FeedbackMetrics.sendCircle) / 2)
                .contentShape(.circle)
        }
        .buttonStyle(.cmuxPressFillInLabel)
        .disabled(!canSend)
        .accessibilityLabel(FeedbackStrings.send)
        .accessibilityIdentifier("settings.feedback.send")
    }

    @ViewBuilder private var status: some View {
        Group {
            if message.trimmingCharacters(in: .whitespacesAndNewlines).utf16.count > FeedbackClient.messageLimit {
                Text(FeedbackStrings.tooLong).foregroundStyle(feedbackTheme.colors.danger.color)
            } else if sending {
                Text(FeedbackStrings.sending)
            } else {
                switch result {
                case .idle: Text(FeedbackStrings.footer)
                case .sent: Text(FeedbackStrings.sent).foregroundStyle(feedbackTheme.colors.success.color)
                case .failed: Text(FeedbackStrings.error).foregroundStyle(feedbackTheme.colors.danger.color)
                }
            }
        }
        .font(feedbackTheme.type.meta)
        .foregroundStyle(feedbackTheme.colors.label2)
        .accessibilityIdentifier("settings.feedback.status")
    }

    private func send() {
        guard canSend else { return }
        focused = false
        editingEmail = false
        enqueue(replyTo)
    }
}

enum FeedbackStrings {
    static let replyEmail = String(localized: "mobile.feedback.replyEmail", defaultValue: "Reply email", bundle: .module)
    static let placeholder = String(localized: "mobile.feedback.placeholder", defaultValue: "Tell us what you think", bundle: .module)
    static let footer = String(localized: "mobile.feedback.footer", defaultValue: "Your feedback is sent to cmux with this app’s version.", bundle: .module)
    static let sending = String(localized: "mobile.feedback.sending", defaultValue: "Sending…", bundle: .module)
    static let sent = String(localized: "mobile.feedback.sent", defaultValue: "Feedback sent. Thanks for helping improve cmux.", bundle: .module)
    static let error = String(localized: "mobile.feedback.error", defaultValue: "Couldn’t send feedback. Check your connection and try again.", bundle: .module)
    static let send = String(localized: "mobile.feedback.title", defaultValue: "Send feedback", bundle: .module)
    static let tooLong = String(localized: "mobile.feedback.tooLong", defaultValue: "Shorten your feedback to 4,000 characters or fewer.", bundle: .module)
}

private enum FeedbackMetrics {
    static let target: CGFloat = 44
    static let edge: CGFloat = 1
    static let draftHeight: CGFloat = 92
    static let cardRadius: CGFloat = 20
    static let textInset: CGFloat = 16
    static let textTop: CGFloat = 18
    static let textBottom: CGFloat = 8
    static let sendCircle: CGFloat = 32
    static let arrowSize: CGFloat = 16
}

private struct FeedbackComposerField: UIViewRepresentable {
    @Binding var text: String
    let placeholder: String
    @Binding var isFocused: Bool
    let onSend: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeUIView(context: Context) -> FeedbackComposerTextView {
        let view = FeedbackComposerTextView()
        view.delegate = context.coordinator
        view.onSend = { [weak coordinator = context.coordinator] in coordinator?.parent.onSend() }
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .clear
        view.textColor = .label
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.autocorrectionType = .no
        view.autocapitalizationType = .none
        view.smartQuotesType = .no
        view.smartDashesType = .no
        view.returnKeyType = .default
        view.text = text
        view.placeholder = placeholder
        view.accessibilityLabel = FeedbackStrings.send
        view.accessibilityIdentifier = "settings.feedback.field"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        return view
    }

    func updateUIView(_ view: FeedbackComposerTextView, context: Context) {
        context.coordinator.parent = self
        if view.isEditable != context.environment.isEnabled { view.isEditable = context.environment.isEnabled }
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
        if isFocused != view.isFirstResponder {
            Task { @MainActor [weak view, weak coordinator = context.coordinator] in
                guard let view, let focus = coordinator?.parent.isFocused else { return }
                if focus, !view.isFirstResponder {
                    if view.window == nil { view.focusWhenInWindow = true } else { view.becomeFirstResponder() }
                } else if !focus {
                    view.focusWhenInWindow = false
                    if view.isFirstResponder { view.resignFirstResponder() }
                }
            }
        }
    }

    static func dismantleUIView(_ view: FeedbackComposerTextView, coordinator: Coordinator) {
        guard coordinator.parent.isFocused else { return }
        let focus = coordinator.parent.$isFocused
        Task { @MainActor in if focus.wrappedValue { focus.wrappedValue = false } }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: FeedbackComposerTextView, context: Context) -> CGSize? {
        uiView.fittingSize(proposedWidth: proposal.width)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: FeedbackComposerField
        var lastTypeSize: DynamicTypeSize?

        init(parent: FeedbackComposerField) { self.parent = parent }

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

private final class FeedbackComposerTextView: ComposerReturnTextView {
    var focusWhenInWindow = false

    init() {
        super.init(policy: ComposerReturnPolicy(style: .chat, maxLines: ComposerFieldHeight.defaultMaxLines))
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
