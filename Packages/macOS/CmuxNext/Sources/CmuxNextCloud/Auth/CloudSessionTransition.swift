/// One change of the signed-in cmux account, as `CloudService`'s account observer sees it: the
/// account scope (user and team) it last saw and the one it sees now, `nil` when signed out.
///
/// `ended` covers every way a session goes: the person's Sign out, and also a refresh token the
/// server refused, a sign-out on another device or a Keychain that would not hand back the
/// tokens. Those last three never run Sign out's own hooks, so the account's per-account caches
/// (agent pane chat tails, peer tails) are cleared on `ended`, not only in Sign out. Clearing is
/// idempotent: after Sign out it clears nothing more. What a session ending by itself must keep
/// (paired phones, `IPhoneHostService.signOutStarted`) stays in Sign out's hooks only.
public enum CloudSessionTransition: Equatable, Sendable {
    /// A launch that restored no session, or signed out again: nothing to clear.
    case stillSignedOut
    /// The first session, a sign back in, or the same account seen again.
    case signedIn
    /// Another user or team signed in over a live session.
    case switched
    /// A live session ended, whichever way.
    case ended

    public init(from last: String?, to next: String?) {
        switch (last, next) {
        case (nil, nil): self = .stillSignedOut
        case (nil, .some): self = .signedIn
        case (.some, nil): self = .ended
        case let (.some(last), .some(next)): self = last == next ? .signedIn : .switched
        }
    }
}
