public import CmuxNextAgentPane
public import CmuxNextDaemonService
public import Foundation

/// The chat that opened a diff tab (hq #7563): Send to agent hands it the tab's review comments as
/// one prompt, through the tab's session host when that host answers `diff.comments.send`.
public struct DiffTabChat: Sendable {
    /// The chat's session.
    public let session: String
    /// Delivers `(text, promptID)` itself; true when the chat took it. Nil when the tab's session host sends.
    let deliver: (@Sendable (String, String) async -> Bool)?
    /// The chat's review brief for a repository root as JSON; nil when nothing can be asked.
    let brief: (@Sendable (String) async throws -> Data?)?

    public init(session: String, deliver: (@Sendable (String, String) async -> Bool)? = nil,
                brief: (@Sendable (String) async throws -> Data?)? = nil) {
        self.session = session
        self.deliver = deliver
        self.brief = brief
    }

    /// The chat whose session id is `session`, for a diff tab whose session host is `link`'s.
    public static func of(session: String?, on link: AgentPaneGitLink) -> DiffTabChat? {
        of(session: session, hostSends: link.sendsDiffComments)
    }

    /// The tab's chat when its session host answers `diff.comments.send` (`hostSends`), on any machine.
    /// Nil without a session, or when the host cannot send (the local agent daemon path is gone).
    public static func of(session: String?, hostSends: Bool) -> DiffTabChat? {
        guard let session, !session.isEmpty, hostSends else { return nil }
        return DiffTabChat(session: session)
    }

    func send(_ text: String, promptID: String) async -> Bool {
        guard let deliver else { return false }
        return await deliver(text, promptID)
    }
}

/// Why `DiffPageService.open(folder:source:in:focus:)` opened nothing.
public nonisolated enum DiffOpenFailure: Error, Sendable, Equatable {
    /// The folder is in no git repository (or the session host cannot say).
    case notRepository
    /// The folder's machine did not answer (#25581): the reason, naming the machine.
    case unavailable(String)
}
