/// The app's Move to Cloud (`toCloud`) or Bring Back Local of acpmux chat `session` for a phone
/// (`need_chat_move`): nil when it started, else why not (said on the phone).
public typealias MobileHostChatMove = @MainActor @Sendable (_ session: String, _ toCloud: Bool) async -> String?

/// hostd's bounded requests the app answers off the pump (``MobileHostSupervisor``'s `pump`).
extension MobileHostSupervisor {
    /// Fresh app-server carrier facts for hostd's `need_cloud_links` `request`.
    nonisolated static func answerCloudLinks(_ child: MobileHostProcess, links: @escaping @Sendable () async -> MobileHostCloudLinks,
                                             request: UInt64) {
        // task-owner: one bounded hostd request; sends only to the child that asked.
        // Looking up an install token must not hold up pairing or token control lines.
        Task {
            let links = await links()
            if let line = MobileHostLaunch.cloudLinksLine(request: request, links: links) { child.send(line) }
        }
    }

    /// The answer to a phone's chat move when the app wired no ``Inputs/chatMove``.
    static let chatMoveUnwired = "This Mac can't move chats from iPhone yet"

    /// Runs a phone's Move to Cloud / Bring Back Local (`need_chat_move` `request`) as the app's own
    /// action and answers the hostd that asked, once.
    nonisolated static func answerChatMove(_ child: MobileHostProcess, move: MobileHostChatMove?, request: UInt64,
                                           session: String, toCloud: Bool) {
        // task-owner: one bounded hostd request (hostd waits 10 s); sends only to the child that asked.
        Task { @MainActor in
            var refusal: String? = chatMoveUnwired
            if let move { refusal = await move(session, toCloud) }
            child.send(MobileHostLaunch.chatMoveLine(request: request, refusal: refusal))
        }
    }
}
