package import CmuxNextSettings
import Foundation

/// A typed refusal or failure from ``FeedbackControl/submit(email:body:imagePaths:metadata:)``.
package nonisolated struct FeedbackControlError: Error, Equatable, Sendable {
    package let code: String
    package let message: String
    package let data: JSONValue?

    package init(code: String, message: String, data: JSONValue? = nil) {
        self.code = code
        self.message = message
        self.data = data
    }
}

/// `feedback.submit {email, body, image_paths}`: sends a report without the composer, as cmux Classic's
/// `cmux feedback --email E --body B [--image P ...]` did, and answers `{submitted: true, attachment_count}`.
/// A draft the composer's Send would refuse (bad email, empty or too long message, more than 10 images) or a
/// path that is not an image is `invalid_params` and posts nothing; a post the route refuses or that fails is
/// `request_failed`. Each message is the composer's own red line. It shows nothing and moves no focus. Not in
/// a remote relay allowlist: it emails the team from this Mac.
package nonisolated struct FeedbackControl: Sendable {
    package static let methodName = "feedback.submit"
    /// Covers video preparation + the 60 s upload timeout in FeedbackClient.
    package static let deadline: Duration = .seconds(70)

    let client: FeedbackClient
    package let metadata: @MainActor @Sendable () -> FeedbackAppMetadata

    package init(client: FeedbackClient = FeedbackClient(),
                 metadata: @escaping @MainActor @Sendable () -> FeedbackAppMetadata = { FeedbackAppMetadata.current() }) {
        self.client = client
        self.metadata = metadata
    }

    /// Checks the draft as the composer's Send does, reads the images, then posts.
    @concurrent
    package func submit(email: String, body: String, imagePaths: [String],
                        metadata: FeedbackAppMetadata) async throws(FeedbackControlError) -> JSONValue {
        var draft = FeedbackDraft(email: email, message: body)
        if let problem = draft.problem(client.settings) { throw Self.invalid(FeedbackStrings.message(for: problem)) }
        if imagePaths.count > client.settings.maxAttachmentCount { throw Self.invalid(FeedbackStrings.tooManyFiles) }
        for item in await FeedbackAttachment.read(imagePaths.map { URL(fileURLWithPath: $0) }) {
            guard let attachment = item.attachment else {
                throw Self.invalid(FeedbackStrings.invalidImageSelection, data: ["path": .string(item.url.path)])
            }
            draft.attachments.append(attachment)
        }
        draft.email = draft.trimmedEmail
        do throws(FeedbackSubmissionError) {
            try await client.submit(draft, metadata: metadata)
        } catch {
            throw FeedbackControlError(code: "request_failed", message: FeedbackStrings.message(for: error))
        }
        return ["submitted": .bool(true), "attachment_count": .number(Double(draft.attachments.count))]
    }

    private static func invalid(_ message: String, data: JSONValue? = nil) -> FeedbackControlError {
        FeedbackControlError(code: "invalid_params", message: message, data: data)
    }
}
