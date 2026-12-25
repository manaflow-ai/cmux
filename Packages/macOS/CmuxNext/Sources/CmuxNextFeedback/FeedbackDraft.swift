public import Foundation

/// What the composer holds before Send: the email, the message and the images. Its checks are Classic's
/// (`SidebarFeedbackComposerSheet.canSubmit` and `submitFeedback()`), in the same order.
public nonisolated struct FeedbackDraft: Sendable, Equatable {
    public var email: String
    public var message: String
    public var attachments: [FeedbackAttachment]

    public init(email: String = "", message: String = "", attachments: [FeedbackAttachment] = []) {
        self.email = email
        self.message = message
        self.attachments = attachments
    }

    public var trimmedEmail: String { email.trimmingCharacters(in: .whitespacesAndNewlines) }
    public var trimmedMessage: String { message.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Why Send cannot go yet, or nil when it can. The length counts the message as typed, as the counter shows it.
    public func problem(_ settings: FeedbackSettings) -> FeedbackDraftProblem? {
        if !Self.isValidEmail(email) { return .invalidEmail }
        if trimmedMessage.isEmpty { return .emptyMessage }
        if message.count > settings.maxMessageLength { return .messageTooLong }
        if attachments.count > settings.maxAttachmentCount { return .tooManyImages }
        return nil
    }

    private static let emailRegex = try? NSRegularExpression(pattern: #"^[A-Z0-9a-z._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}$"#)

    /// Classic's address check: something@domain.tld, ignoring the spaces around it.
    public static func isValidEmail(_ raw: String) -> Bool {
        let email = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty else { return false }
        return emailRegex?.firstMatch(in: email, range: NSRange(email.startIndex..., in: email)) != nil
    }
}

/// A draft Send refuses before anything goes out.
public nonisolated enum FeedbackDraftProblem: Error, Sendable, Equatable {
    case invalidEmail
    case emptyMessage
    case messageTooLong
    case tooManyImages
}

/// Why a send failed after it started; the composer turns it into Classic's sentence (``FeedbackStrings``).
public nonisolated enum FeedbackSubmissionError: Error, Sendable, Equatable {
    case invalidEndpoint
    case invalidResponse
    case rejected(statusCode: Int)
    case attachmentReadFailed
    case attachmentPreparationFailed
    case transport(URLError.Code)
}
