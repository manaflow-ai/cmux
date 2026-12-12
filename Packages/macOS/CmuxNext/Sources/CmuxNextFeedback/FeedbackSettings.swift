public import Foundation

/// Send Feedback's fixed values, the same as cmux Classic's composer (`FeedbackComposerSettings` in
/// `Packages/macOS/CmuxFeedback` on main): the endpoint `web/app/api/feedback/route.ts` serves, its limits, and
/// the defaults key that remembers the sender's email. A test builds its own to point at a fake endpoint.
public nonisolated struct FeedbackSettings: Sendable, Equatable {
    /// The `UserDefaults` key the sender's email is kept under (Classic's key, so the name reads the same).
    public var storedEmailKey: String
    /// The environment variable that points the composer at another endpoint (a local `web/` dev server).
    public var endpointEnvironmentKey: String
    /// The feedback route on cmux.com; it emails the team (`web/app/api/feedback/route.ts`).
    public var defaultEndpoint: String
    /// The address the composer names when sending fails.
    public var foundersEmail: String
    /// The longest message the route accepts, in characters (its zod schema's `max(4000)`).
    public var maxMessageLength: Int
    /// The most images one report carries (the route's `maxAttachmentCount`).
    public var maxAttachmentCount: Int
    /// What the attached images may weigh together after downsampling, kept under the route's 4 MB cap
    /// and Vercel's 4.5 MB request body limit with room for the text fields.
    public var targetTotalAttachmentUploadBytes: Int

    public init(
        storedEmailKey: String = "sidebarHelpFeedbackEmail",
        endpointEnvironmentKey: String = "CMUX_FEEDBACK_API_URL",
        defaultEndpoint: String = "https://cmux.com/api/feedback",
        foundersEmail: String = "founders@cmux.com",
        maxMessageLength: Int = 4_000,
        maxAttachmentCount: Int = 10,
        targetTotalAttachmentUploadBytes: Int = 3_500_000
    ) {
        self.storedEmailKey = storedEmailKey
        self.endpointEnvironmentKey = endpointEnvironmentKey
        self.defaultEndpoint = defaultEndpoint
        self.foundersEmail = foundersEmail
        self.maxMessageLength = maxMessageLength
        self.maxAttachmentCount = maxAttachmentCount
        self.targetTotalAttachmentUploadBytes = targetTotalAttachmentUploadBytes
    }

    /// The endpoint to post to: `endpointEnvironmentKey`'s value when set, else ``defaultEndpoint``.
    public func endpointURL(environment: [String: String] = ProcessInfo.processInfo.environment) -> URL? {
        if let override = environment[endpointEnvironmentKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty {
            return URL(string: override)
        }
        return URL(string: defaultEndpoint)
    }
}
