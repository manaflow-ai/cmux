import Foundation

/// The chat on this Mac that opened a diff tab (hq #7563): Send to agent hands it the tab's review
/// comments as one prompt, through acpmux (the Feed's reply path).
public struct DiffTabChat: Sendable {
    /// Delivers `(session, text, promptID)` through this Mac's acpmux; true when the chat took it.
    public typealias Sender = @Sendable (_ session: String, _ text: String, _ promptID: String) async -> Bool

    /// The chat's acpmux session.
    public let session: String
    /// Delivers `(text, promptID)` through this Mac's acpmux; true when the chat took it. A resend
    /// with the same prompt id is delivered once. Nil when the tab's session host sends.
    let deliver: (@Sendable (String, String) async -> Bool)?

    public init(session: String, deliver: (@Sendable (String, String) async -> Bool)? = nil) {
        self.session = session
        self.deliver = deliver
    }

    /// The chat whose acpmux session id is `session`, for a diff tab whose session host is `link`'s.
    public static func of(session: String?, on link: any DiffGitLink, send: @escaping Sender) -> DiffTabChat? {
        of(session: session, hostSends: link.sendsDiffComments, isLocal: link.isLocal, send: send)
    }

    /// The tab's chat: sent to by its session host when that host answers `diff.comments.send`
    /// (`hostSends`), on any machine; otherwise only when it runs on this Mac (`isLocal`), through
    /// `send`. Nil without a session, or for another machine whose host cannot send.
    public static func of(session: String?, hostSends: Bool, isLocal: Bool, send: @escaping Sender) -> DiffTabChat? {
        guard let session, !session.isEmpty else { return nil }
        if hostSends { return DiffTabChat(session: session) }
        guard isLocal else { return nil }
        return DiffTabChat(session: session, deliver: { text, promptID in
            await send(session, text, promptID)
        })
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
