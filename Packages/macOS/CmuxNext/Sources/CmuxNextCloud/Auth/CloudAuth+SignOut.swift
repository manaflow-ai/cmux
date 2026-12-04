public import CmuxAuthRuntime

extension CloudAuth {
    /// The account went away on its own (its session was revoked or expired), not by the person's sign-out:
    /// the app says "cmux is signed out" and asks to sign in again, and the iPhone host tells phones the Mac
    /// is signed out instead of going quiet (I29). Observable (the coordinator's `lastSignOut` and
    /// `isAuthenticated` are). False once signed in again.
    public var sessionEndedOnItsOwn: Bool {
        !isSignedIn && coordinator.lastSignOut?.ending == .sessionEnded
    }

    /// The last local sign-out (how it ended and why), for telemetry; nil before the first this launch.
    public var lastSignOut: AuthSignOutRecord? { coordinator.lastSignOut }
}

extension CloudAuth {
    /// Calls `body` after every local sign-out with how it ended (`deliberate`, `session_ended`, `other`) and the
    /// coordinator's fixed reason line, for telemetry. One observer: a second call replaces the first.
    public func observeSignOuts(_ body: @escaping @MainActor (_ ending: String, _ reason: String) -> Void) {
        coordinator.onSignOut = { body($0.ending.rawValue, $0.reason) }
    }
}

/// When the "cmux is signed out" toast shows and goes (I29). Pure: the app feeds it each change of
/// ``CloudAuth/sessionEndedOnItsOwn`` and whether a window is open, and shows or dismisses what it says.
/// One toast per ended session: closed by the person, it stays closed until the next sign-in ends.
public struct SignedOutPromptGate: Equatable, Sendable {
    public enum Step: Equatable, Sendable { case none, show, dismiss }
    /// A toast went up for the current ended session (shown, or shown and closed).
    public private(set) var shown = false

    public init() {}

    public mutating func next(sessionEnded: Bool, hasWindow: Bool) -> Step {
        guard sessionEnded else {
            defer { shown = false }
            return shown ? .dismiss : .none
        }
        guard !shown, hasWindow else { return .none }
        shown = true
        return .show
    }
}
