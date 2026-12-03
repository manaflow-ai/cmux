import CmuxDomain
import CmuxMobileAuth

/// The bridge's words for failures. Nothing here shows an error's own dump: a message is either
/// written here or is a sentence the old layer already wrote for the person.
extension UserFacingError {
    /// The action is in the app's ports but the data plane below cannot do it yet.
    static func notAvailableYet(_ action: String) -> UserFacingError {
        UserFacingError(title: "\(action) isn't available yet", message: nil, isRetryable: false)
    }

    static let macNotConnected = UserFacingError(
        title: "Mac not connected",
        message: "Open cmux on the Mac, then try again."
    )

    /// A failed sign-in step, said with the old sign-in model's own sentence for the failure
    /// (offline, timed out, a wrong code), or "Try again." when it has none.
    @MainActor
    static func signIn(_ error: any Error, title: String) -> UserFacingError {
        UserFacingError(title: title, message: CmuxMobileAuthModel.message(for: error) ?? "Try again.")
    }
}
