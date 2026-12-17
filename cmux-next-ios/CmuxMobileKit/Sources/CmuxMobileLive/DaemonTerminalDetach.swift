import Foundation

/// What a `detached` event from the Mac's daemon means for the phone's view of a terminal.
///
/// The daemon detaches a view for reasons that leave the terminal running on the Mac
/// (cmux-terminal-sizing `detach_reason`, sent by cmux-tui-core `server/disconnect.rs`):
///
/// - `network`: the daemon dropped this connection (a write that timed out, a dead socket).
/// - `host-shutdown`: the daemon is restarting or handing over to a new owner (an update).
/// - `disconnected-by`: another participant disconnected this view on purpose (`by` names them).
/// - `superseded`: another attach took this view's place.
/// - none: the attach's stream ended. That is the terminal's own end (its process exited, its
///   tab closed), or the attach was cancelled under a terminal that lives on.
///
/// Every one of these used to end the session for good: the phone wrote "[Detached: network]",
/// reported an exit and refused input while the terminal kept running on the Mac (Tim, a Codex
/// lane that accepted a message and then took no more). Now only the Mac's own answer ends it:
/// the reattach asks `resolve-terminal`, which says whether the terminal exited or is gone
/// (``DaemonTerminalSession``'s `terminalGone`).
enum DaemonTerminalDetach: Equatable, Sendable {
    /// The terminal lives on: attach again by itself, with backoff, keeping what was typed.
    case reattach
    /// Someone disconnected this view on purpose: never attach again by itself (two phones that
    /// each took the view back automatically would take turns forever). The page's top toast says
    /// who (`message`), with Retry; Retry or a typed key attaches again.
    case heldForPerson(message: String)
    /// The stream ended and the phone has no id to ask the Mac about the terminal by: the end.
    case ended

    /// The wire values of `reason` (cmux-terminal-sizing `detach_reason`).
    static let network = "network"
    static let disconnectedBy = "disconnected-by"
    static let hostShutdown = "host-shutdown"
    static let superseded = "superseded"

    /// `canAskWhere`: the session knows the terminal's durable id (or its tab's), so a reattach
    /// asks the Mac where it is and learns whether it exited, instead of attaching a bare number.
    static func classify(reason: String?, by: String?, canAskWhere: Bool) -> Self {
        switch reason {
        case network, hostShutdown:
            return .reattach
        case disconnectedBy:
            return .heldForPerson(message: disconnectedMessage(by: by))
        case superseded:
            return .heldForPerson(message: supersededMessage)
        default:
            // No reason (or one this phone does not know yet): the stream ended. Only the Mac can
            // say whether the terminal did.
            return canAskWhere ? .reattach : .ended
        }
    }

    /// The top toast's line after a `disconnected-by` detach (Retry sits beside it).
    nonisolated static func disconnectedMessage(by: String?) -> String {
        guard let by = by.flatMap({ $0.isEmpty ? nil : $0 }) else { return "Disconnected from this terminal" }
        return "Disconnected by \(by)"
    }

    /// The top toast's line after a `superseded` detach (Retry sits beside it).
    nonisolated static let supersededMessage = "Opened in another view"
}
