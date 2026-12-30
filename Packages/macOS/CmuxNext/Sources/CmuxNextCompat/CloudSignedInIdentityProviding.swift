/// Minimal signed-in identity seam (`CloudAuth`) so `CmuxNextServer` checks own-machine joins
/// without depending on `CmuxNextCloud`.
@MainActor
public protocol CloudSignedInIdentityProviding: AnyObject {
    var isSignedIn: Bool { get }
    var platformUserID: String? { get }
}
