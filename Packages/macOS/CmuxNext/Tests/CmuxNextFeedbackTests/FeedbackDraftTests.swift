import Foundation
import Testing
@testable import CmuxNextFeedback

/// Send's checks are Classic's, in Classic's order, against the route's limits.
@Suite struct FeedbackDraftTests {
    let settings = FeedbackSettings()

    @Test func emailCheckMatchesClassic() {
        #expect(FeedbackDraft.isValidEmail("you@example.com"))
        #expect(FeedbackDraft.isValidEmail("  first.last+cmux@sub.example.co  "))
        #expect(!FeedbackDraft.isValidEmail(""))
        #expect(!FeedbackDraft.isValidEmail("you@example"))
        #expect(!FeedbackDraft.isValidEmail("you example.com"))
        #expect(!FeedbackDraft.isValidEmail("@example.com"))
    }

    @Test func problemsComeInClassicsOrder() {
        #expect(FeedbackDraft(email: "nope", message: "").problem(settings) == .invalidEmail)
        #expect(FeedbackDraft(email: "you@example.com", message: " \n ").problem(settings) == .emptyMessage)
        let long = String(repeating: "a", count: settings.maxMessageLength + 1)
        #expect(FeedbackDraft(email: "you@example.com", message: long).problem(settings) == .messageTooLong)
        #expect(FeedbackDraft(email: "you@example.com", message: "Hi").problem(settings) == nil)
    }

    /// The counter shows the message as typed, so the limit counts the spaces around it too.
    @Test func lengthCountsTheMessageAsTyped() {
        let text = String(repeating: "a", count: settings.maxMessageLength - 1) + "  "
        #expect(FeedbackDraft(email: "you@example.com", message: text).problem(settings) == .messageTooLong)
    }

    @Test func elevenImagesAreTooMany() {
        let images = (0..<11).map {
            FeedbackAttachment(url: URL(fileURLWithPath: "/tmp/\($0).png"), fileName: "\($0).png", fileSize: 1, mimeType: "image/png")
        }
        #expect(FeedbackDraft(email: "you@example.com", message: "Hi", attachments: images).problem(settings) == .tooManyImages)
    }

    @Test func endpointIsCmuxComUnlessTheEnvironmentNamesAnother() {
        #expect(settings.endpointURL(environment: [:])?.absoluteString == "https://cmux.com/api/feedback")
        #expect(settings.endpointURL(environment: ["CMUX_FEEDBACK_API_URL": "  "])?.absoluteString == "https://cmux.com/api/feedback")
        #expect(settings.endpointURL(environment: ["CMUX_FEEDBACK_API_URL": "http://localhost:3000/api/feedback"])?
            .absoluteString == "http://localhost:3000/api/feedback")
    }

    /// The red line says Classic's sentence for each failure.
    @Test func failuresReadAsClassicsSentences() {
        #expect(FeedbackStrings.message(for: .rejected(statusCode: 429)) == "Too many feedback attempts. Please try again later.")
        #expect(FeedbackStrings.message(for: .rejected(statusCode: 413)) == "Check your message and attachments, then try again.")
        #expect(FeedbackStrings.message(for: .rejected(statusCode: 503))
            == "Feedback is unavailable right now. Email founders@cmux.com instead.")
        #expect(FeedbackStrings.message(for: .transport(.notConnectedToInternet))
            == "Couldn't send feedback. Check your connection and try again.")
        #expect(FeedbackStrings.message(for: .transport(.timedOut)) == "Couldn't send feedback. Please try again.")
        #expect(FeedbackStrings.message(for: .invalidEmail) == "Enter a valid email address.")
    }
}
