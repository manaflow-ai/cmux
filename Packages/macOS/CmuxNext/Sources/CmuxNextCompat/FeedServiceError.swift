public import Foundation

/// Error thrown by API / feed owner calls.
public enum FeedServiceError: Error, Sendable {
    /// No signed-in account.
    case signedOut
    /// The reply was not a JSON object.
    case badReply
    /// The owner refused: its error `code` and `message`.
    case owner(code: String, message: String)
}
