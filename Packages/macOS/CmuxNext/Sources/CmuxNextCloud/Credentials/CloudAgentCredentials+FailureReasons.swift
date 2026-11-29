import Foundation

extension CloudAgentCredentials.Failure {
    /// This Mac's acpmux person line did not open (acpmux not running, or no socket).
    public static let personLineClosed = "acpmux.person_line_closed"
    /// The line opened but acpmux did not prove it is the person's.
    public static let notPerson = "acpmux.not_person"
    /// acpmux answered the credential read with neither a credential nor a reason.
    public static let noReply = "acpmux.no_reply"

    /// A short code naming this failure, for a start's refusal to carry beside its words: the refusal's
    /// reason, or `credential.unavailable` for a connection this Mac could not give.
    public var reasonCode: String {
        switch self {
        case .refused(let reason): reason
        case .unavailable: "credential.unavailable"
        }
    }
}
