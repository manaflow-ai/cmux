/// Which account a running host serves, and whether its stop signs off (moved out of IPhoneHostService.swift).
extension IPhoneHostService {
    /// The account (Stack user id) of a running key (`<user> NUL <team>`).
    static func owner(of key: String) -> String? {
        key.split(separator: "\u{0}", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init).flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether a stopping host tells the service this Mac is signed out first (I29, PROTOCOL.md "Signed-out Mac"):
    /// only when a running host's account went away on its own (revoked or expired), so phones show this Mac
    /// signed out instead of "Last seen". Turning iPhone connections off, or the person's own sign-out, stops it
    /// quietly.
    static func signsOff(wasRunning: Bool, allowed: Bool, signedIn: Bool, sessionEnded: () -> Bool) -> Bool {
        wasRunning && allowed && !signedIn && sessionEnded()
    }
}
