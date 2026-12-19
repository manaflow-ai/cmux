#if os(iOS)
import CmuxSpinner
import CmuxMobileDesign
import CmuxMobileModel
import SwiftUI
import UIKit

private let feedbackTheme = CmuxMobileTheme.standard

/// The inline Settings feedback composer. Its field and send circle intentionally follow the
/// agent chat composer so feedback has the same typing, keyboard and focus behavior.
struct FeedbackComposer: View {
    let initialEmail: String?
    let client: FeedbackClient
    @State private var message = ""
    @State private var replyEmail: String
    @State private var focused = false
    @State private var state: SubmissionState = .idle

    init(email: String?, client: FeedbackClient = FeedbackClient()) {
        initialEmail = email
        self.client = client
        _replyEmail = SwiftUI.State(initialValue: email ?? "")
    }

    private enum SubmissionState: Equatable {
        case idle
        case sending
        case sent
        case error
    }

    private enum DemoMode: Equatable {
        case sending
        case success
        case error

        #if DEBUG
        init?(environment: [String: String] = ProcessInfo.processInfo.environment) {
            switch environment["CMUX_MOBILE_FEEDBACK_DEMO"] {
            case "sending": self = .sending
            case "success": self = .success
            case "error": self = .error
            default: return nil
            }
        }
        #endif
    }

    private var trimmedMessage: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedEmail: String { replyEmail.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hasEmail: Bool { FeedbackClient.isValidEmail(trimmedEmail) }
    private var canSend: Bool { !trimmedMessage.isEmpty && hasEmail && state != .sending }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if initialEmail == nil {
                TextField(FeedbackStrings.replyEmail, text: $replyEmail)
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
                    .padding(.horizontal, FeedbackMetrics.textInset)
                    .padding(.top, FeedbackMetrics.textTop)
                    .padding(.bottom, FeedbackMetrics.textBottom)

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if state == .sending {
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
            .cmuxMobileGlassEffect(.regular, in: RoundedRectangle(cornerRadius: FeedbackMetrics.cardRadius, style: .continuous))
            .accessibilityIdentifier("settings.feedback")

            status
        }
        .onChange(of: message) { _, value in
            if state == .sent, !value.isEmpty { state = .idle }
        }
        .task {
            #if DEBUG
            if let demo = DemoMode(), demo == .sending, message.isEmpty {
                message = FeedbackStrings.demoMessage
                state = .sending
            }
            #endif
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
        switch state {
        case .idle:
            Text(FeedbackStrings.footer)
                .font(feedbackTheme.type.meta)
                .foregroundStyle(feedbackTheme.colors.label2)
                .accessibilityIdentifier("settings.feedback.status")
        case .sending:
            Text(FeedbackStrings.sending)
                .font(feedbackTheme.type.meta)
                .foregroundStyle(feedbackTheme.colors.label2)
                .accessibilityIdentifier("settings.feedback.status")
        case .sent:
            Text(FeedbackStrings.sent)
                .font(feedbackTheme.type.meta)
                .foregroundStyle(feedbackTheme.colors.success.color)
                .accessibilityIdentifier("settings.feedback.status")
        case .error:
            Text(FeedbackStrings.error)
                .font(feedbackTheme.type.meta)
                .foregroundStyle(feedbackTheme.colors.danger.color)
                .accessibilityIdentifier("settings.feedback.error")
        }
    }

    private func send() {
        guard canSend else { return }
        state = .sending
        let outgoingMessage = trimmedMessage
        let outgoingEmail = trimmedEmail
        #if DEBUG
        if let demo = DemoMode() {
            if demo == .sending { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(450))
                guard !Task.isCancelled else { return }
                finish(demo == .success)
            }
            return
        }
        #endif
        Task { @MainActor in
            do {
                try await client.submit(email: outgoingEmail, message: outgoingMessage,
                                       metadata: FeedbackAppMetadata.current())
                finish(true)
            } catch {
                finish(false)
            }
        }
    }

    private func finish(_ success: Bool) {
        if success {
            message = ""
            focused = false
            state = .sent
            feedbackTheme.haptics.success()
        } else {
            state = .error
            feedbackTheme.haptics.error()
        }
    }
}

private enum FeedbackStrings {
    static let replyEmail = String(localized: "mobile.feedback.replyEmail", defaultValue: "Reply email", bundle: .module)
    static let placeholder = String(localized: "mobile.feedback.placeholder", defaultValue: "Tell us what you think", bundle: .module)
    static let footer = String(localized: "mobile.feedback.footer", defaultValue: "Your feedback is sent to cmux with this app’s version.", bundle: .module)
    static let sending = String(localized: "mobile.feedback.sending", defaultValue: "Sending…", bundle: .module)
    static let sent = String(localized: "mobile.feedback.sent", defaultValue: "Feedback sent. Thanks for helping improve cmux.", bundle: .module)
    static let error = String(localized: "mobile.feedback.error", defaultValue: "Couldn’t send feedback. Check your connection and try again.", bundle: .module)
    static let send = String(localized: "mobile.feedback.send", defaultValue: "Send feedback", bundle: .module)
    static let demoMessage = "A feedback preview"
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
        view.accessibilityIdentifier = "settings.feedback.field"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.required, for: .vertical)
        return view
    }

    func updateUIView(_ view: FeedbackComposerTextView, context: Context) {
        context.coordinator.parent = self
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
