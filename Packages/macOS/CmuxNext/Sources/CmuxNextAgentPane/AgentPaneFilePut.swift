public import Foundation

/// Why a file the person dropped into a chat did not reach the machine its agent runs on
/// (``AgentPaneHostProviding/putFile(sessionId:name:data:)``).
public nonisolated enum AgentPaneFilePutFailure: Error, Equatable, Sendable {
    /// The host takes no files: the chat takes no uploads and the composer keeps its own note.
    case unsupported
    /// The machine refused the file as too large; this Mac sets no size limit.
    case tooLarge
    /// No answer, a refusal, or a write that failed.
    case failed

    /// The failure a host call threw: anything but a ``AgentPaneFilePutFailure`` is ``failed``.
    public init(_ error: any Error) {
        self = error as? Self ?? .failed
    }
}
