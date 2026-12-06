import Foundation

/// How often the phone tries again by itself, and when it stops: each automatic retry here has a
/// last try, after which the failure stays on screen with the person's Retry.
public enum RetryBounds {
    /// A workspaces channel lost on a link that stays up (it closed under the list, or its setup
    /// got no answer): 0.25 s, 1 s, 2 s, 4 s, 8 s, 15 s, then the Workspaces list's Retry.
    /// `attempt` counts from 0. Nil: stop trying by itself.
    public static func workspacesRebindDelay(attempt: Int) -> Duration? {
        let backoff: [Duration] = [.milliseconds(250), .seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15)]
        guard attempt >= 0, attempt < backoff.count else { return nil }
        return backoff[attempt]
    }

    /// The tries above are one link's: a list bound again that is lost again within this keeps
    /// counting them, so a Mac that drops each new channel soon after its list never loads the list
    /// over and over. Held this long, the next loss starts the tries over.
    public static let workspacesRebindHeld: Duration = .seconds(30)
}
