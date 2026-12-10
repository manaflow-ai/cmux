/// Where a ``BrowserPasskeyRequest`` stands, as the agent reads it.
public enum BrowserPasskeyStatus: String, Sendable, Hashable {
    /// Waiting for the person to click the request.
    case pending
    /// The trigger ran: the tab was in front of the person, or they clicked the request.
    case triggered
    /// The person clicked the request but its tab was gone or the trigger failed.
    case failed
    /// The request lapsed before the person answered; nothing ran.
    case expired
    /// No such request: replaced by a newer one, or never raised.
    case unknown
}
