import CmuxNextCloud
import Testing

/// The cmux account's lifecycle for a new user, as the account observer classifies it: first
/// launch signed out, sign in, sign out, sign back in, a team switch, an expired session, and an
/// offline launch that restores nothing. Only a live session ending clears per-account caches.
@Suite struct CloudSessionTransitionTests {
    @Test func walksANewUsersLifecycle() {
        let user = "user-1\u{0}"
        let team = "user-1\u{0}team-1"
        let steps: [(String?, String?, CloudSessionTransition)] = [
            (nil, nil, .stillSignedOut), // first launch, signed out (or offline with no session)
            (nil, user, .signedIn), // sign in
            (user, user, .signedIn), // the same account seen again (a revalidation)
            (user, team, .switched), // a team picked
            (team, nil, .ended), // Sign out, or the session expired / was ended remotely
            (nil, nil, .stillSignedOut), // still signed out: nothing more to clear
            (nil, user, .signedIn), // sign back in
            (user, nil, .ended), // an expired session
        ]
        for (last, next, expected) in steps {
            #expect(CloudSessionTransition(from: last, to: next) == expected, "\(String(describing: last)) -> \(String(describing: next))")
        }
    }
}
