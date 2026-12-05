import Foundation

/// The composer's text (Resources/Localizable.xcstrings), under cmux Classic's keys and translations.
nonisolated enum FeedbackStrings {
    static func text(_ key: StaticString, _ value: String.LocalizationValue) -> String {
        String(localized: key, defaultValue: value, bundle: .localizedModule)
    }

    static var title: String { text("sidebar.help.feedback.title", "Send Feedback") }
    static var note: String { text("sidebar.help.feedback.note", "You can also reach us at founders@cmux.com.") }
    static var email: String { text("sidebar.help.feedback.email", "Your Email") }
    static var emailPlaceholder: String { text("sidebar.help.feedback.emailPlaceholder", "you@example.com") }
    static var message: String { text("sidebar.help.feedback.message", "Message") }
    static var messagePlaceholder: String {
        text("sidebar.help.feedback.messagePlaceholder", "Share feedback, feature requests, or issues.")
    }
    static var attachImages: String { text("sidebar.help.feedback.attachImages", "Attach Images") }
    static var attachImagesTitle: String { text("sidebar.help.feedback.attachImages.title", "Attach Images") }
    static var attachImagesPrompt: String { text("sidebar.help.feedback.attachImages.prompt", "Attach") }
    static var attachmentsHint: String { text("sidebar.help.feedback.attachmentsHint", "Up to 10 images.") }
    static var removeAttachment: String { text("sidebar.help.feedback.removeAttachment", "Remove") }
    static var cancel: String { text("sidebar.help.feedback.cancel", "Cancel") }
    static var send: String { text("sidebar.help.feedback.send", "Send") }
    static var sending: String { text("sidebar.help.feedback.sending", "Sending…") }
    static var done: String { text("sidebar.help.feedback.done", "Done") }
    static var successTitle: String { text("sidebar.help.feedback.successTitle", "Thanks for the feedback.") }
    static var successBody: String { text("sidebar.help.feedback.successBody", "You can also reach us at founders@cmux.com.") }
    static var tooManyImages: String { text("sidebar.help.feedback.tooManyImages", "You can attach up to 10 images.") }
    static var invalidImageSelection: String {
        text("sidebar.help.feedback.invalidImageSelection", "One of the selected files could not be attached.")
    }

    /// The red line under the form for a draft Send refused.
    static func message(for problem: FeedbackDraftProblem) -> String {
        switch problem {
        case .invalidEmail: text("sidebar.help.feedback.invalidEmail", "Enter a valid email address.")
        case .emptyMessage: text("sidebar.help.feedback.emptyMessage", "Enter a message before sending.")
        case .messageTooLong: text("sidebar.help.feedback.messageTooLong", "Your message is too long.")
        case .tooManyImages: tooManyImages
        }
    }

    /// The red line under the form for a send that failed: Classic's sentence for each failure.
    static func message(for error: FeedbackSubmissionError) -> String {
        switch error {
        case .invalidEndpoint: endpointError
        case .invalidResponse: genericError
        case .attachmentReadFailed: invalidImageSelection
        case .attachmentPreparationFailed:
            // retry-prompt-ok: the person removes images first; the same images can never fit
            text("sidebar.help.feedback.totalImagesTooLarge", "These images are too large to send together. Remove a few and try again.")
        case .transport(let code):
            // retry-prompt-ok: re-sending emails the team again, and an image or message the route refused must change first; the person chooses
            code == .notConnectedToInternet || code == .networkConnectionLost
                ? text("sidebar.help.feedback.connectionError", "Couldn't send feedback. Check your connection and try again.")
                : genericError
        case .rejected(let status):
            switch status {
            // retry-prompt-ok: re-sending emails the team again, and an image or message the route refused must change first; the person chooses
            case 400, 413, 415: text("sidebar.help.feedback.validationError", "Check your message and attachments, then try again.")
            // retry-prompt-ok: the route is rate limiting this sender; an automatic retry only adds to it
            case 429: text("sidebar.help.feedback.rateLimited", "Too many feedback attempts. Please try again later.")
            case 500...599: endpointError
            default: genericError
            }
        }
    }

    // retry-prompt-ok: re-sending emails the team again, and an image or message the route refused must change first; the person chooses
    private static var genericError: String { text("sidebar.help.feedback.genericError", "Couldn't send feedback. Please try again.") }
    private static var endpointError: String {
        text("sidebar.help.feedback.endpointError", "Feedback is unavailable right now. Email founders@cmux.com instead.")
    }
}
