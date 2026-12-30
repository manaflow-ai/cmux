public import Foundation

/// The owning session daemon's side of a chat on another machine (`agent-session-attach-v1`,
/// cmux-tui/spec/commands.md "Agent session attach"): typed calls on ONE store tab. The daemon
/// pins the acpmux session from its own record, so nothing here names a session, a folder or a
/// command. JSON values travel as `Data` (the daemon's own JSON).
public nonisolated protocol AgentSessionRemoteClient: Sendable {
    /// True when this wire observes a session without permission to prompt, cancel or answer it.
    var isReadOnly: Bool { get }
    /// Subscribes and returns acpmux's attach page `{session, events, hasMore, lastSeq}`.
    /// Events then go to `handler` until ``detach()``, ``close()`` or a `.closed` event.
    func attach(_ page: AgentSessionPage, events handler: @escaping @Sendable (AgentSessionRemoteEvent) -> Void) async throws -> Data
    /// A page of the attached session's log (`{events, hasMore, lastSeq}`).
    func events(_ page: AgentSessionPage) async throws -> Data
    /// Sends one text prompt; answers `{prompt_id, turn_id, queued}` once acpmux recorded it.
    func prompt(id: String, text: String) async throws -> Data
    /// Sends ordered ACP content, including images and file links, to the owning session.
    func prompt(id: String, content: Data) async throws -> Data
    /// A prompt that steers into the running turn (`agent-session-steer-v1`): the owner's or a
    /// Cloud team member's. A client without the verb queues it as a plain prompt.
    func prompt(id: String, text: String, steer: Bool) async throws -> Data
    func prompt(id: String, content: Data, steer: Bool) async throws -> Data
    /// The owner runs (`approve`) or drops a prompt held for them, a link guest's
    /// (`agent-session-queue-decision-v1`).
    func queueApprove(promptID: String, turnID: String, revision: UInt64) async throws -> Data
    func queueDecline(promptID: String) async throws -> Data
    func cancel() async throws
    /// Answers a permission request the daemon announced on this attachment, with a question's
    /// `answers` and `annotations` (JSON) and the person's decision proof of a relayed allow when
    /// the pane made one (cx-0q7o; acpmux decides, and an answer's proof covers both).
    func permission(id: String, option: String, answers: Data?, annotations: Data?, decisionNonce: String?,
                    personDecision: String?) async throws
    func detach() async
    /// Ends the attachment and its daemon connection.
    func close() async
    /// The chats the attached session started on that machine, as its acpmux summarizes them
    /// (`{sessions}`, `agent-session-children-v1`); their changes then arrive as `.changed`.
    func children() async throws -> Data
    /// Reads one image from the attached chat's host, as `{mimeType, data}` with base64 bytes.
    func media(path: String) async throws -> Data
    /// Reads one byte range of a video on the attached chat's host, as
    /// `{offset, size, identity, data, mimeType?, handle?}` (``AgentPaneRemoteMedia``).
    func mediaRange(path: String, offset: Int, length: Int, handle: String?) async throws -> Data
    /// The person starts or stops typing in the chat (`agent-session-presence-v1`).
    func typing(_ on: Bool) async throws
    /// Whether the person's window shows the chat now (`agent-session-presence-v1`).
    func view(_ visible: Bool) async throws
    /// The person's attention state and last on-screen sequence when supported by the owning
    /// daemon (`agent-session-attention-v1`). The default keeps older clients visible-only.
    /// Answers acpmux's answer to `_acpmux/view` (`{lastReturn?, readThrough?}`) as JSON.
    func view(_ visible: Bool, attending: Bool?, seenSeq: UInt64?) async throws -> Data
    /// The person's model, mode and option picks for the chat (`agent-session-settings-v1`):
    /// acpmux's `session/set_model`, `session/set_mode` and `session/set_config_option` on that
    /// machine, answered as acpmux answers them (a config option answers `{configOptions}`).
    func setModel(_ modelId: String) async throws -> Data
    func setMode(_ modeId: String) async throws -> Data
    func setConfig(id configId: String, value: String) async throws -> Data
    /// The attached session's context inventory and saved cmux-added overrides.
    func context() async throws -> Data
    /// Saves or resets a cmux-added user/project override on the attached session's machine.
    func setContextOverride(scope: String, text: String?, partId: String?) async throws -> Data
    /// Whether that machine's daemon relays a Cloud chat's own sign-in (`agent-session-login-v1`).
    func servesLogin() async -> Bool
    /// One step of the chat's agent's own sign-in on that machine (`agent-session-login-v1`):
    /// acpmux's `_acpmux/agent_login/<op>` answer, or `{refused: {reason}}`. `fields` are the
    /// daemon's (`agent`, `login_id`, `code`, `key`); the code and key are never logged.
    func login(_ op: String, _ fields: [String: String]) async throws -> Data
    /// The composer's `/btw <question>` on that machine (`agent-session-btw-v1`): acpmux's inline
    /// side question about the chat, `{text}` or `{refused: {reason}}`.
    func btw(_ question: String) async throws -> Data
    /// Whether that machine's daemon forks this chat through a turn there (`agent-session-fork-v1`).
    func servesFork() async -> Bool
    /// Whether that machine's daemon also forks this chat as it is now (`agent-session-fork-live-v1`).
    func servesLiveFork() async -> Bool
    /// Fork from here and Fork Conversation (`agent-session-fork-v1`): that machine's acpmux forks
    /// this chat through the turn `throughSeq` ends, or as it is now with `throughSeq` nil
    /// (`agent-session-fork-live-v1`), leaving it as it is. Answers `{sessionId}`: the fork's id on
    /// that machine.
    func fork(throughSeq: Int?) async throws -> Data
    /// Whether that machine's daemon opens a side chat of this chat there (`agent-session-side-v1`).
    func servesSide() async -> Bool
    /// New side chat and `/side [prompt]` (`agent-session-side-v1`): that machine's acpmux forks
    /// this chat (`throughSeq` nil: as it is now), tags the fork its side chat and sends it
    /// `prompt`. Answers `{sessionId, prompted, notSent?}`: the side chat's id on that machine, and
    /// why acpmux did not take `prompt` when it did not.
    func side(throughSeq: Int?, prompt: String?, promptID: String) async throws -> Data
    /// The app's answer to a call an agent in the chat made on that machine (`.hostCall`,
    /// `agent-session-host-call-v1`, cmux#66086): `result` (JSON) or a refusal's code and message.
    func hostReply(callID: UInt64, result: Data?, errorCode: String?, errorMessage: String?) async throws
}

extension AgentSessionRemoteClient {
    /// Older clients retain their text-only behavior; multimodal content requires the new relay.
    public func prompt(id: String, content: Data) async throws -> Data {
        let text = try await extractPromptTextOffMain(content)
        return try await prompt(id: id, text: text)
    }
    /// A client without `agent-session-steer-v1` queues a steer as a plain prompt.
    public func prompt(id: String, text: String, steer: Bool) async throws -> Data { try await prompt(id: id, text: text) }
    public func prompt(id: String, content: Data, steer: Bool) async throws -> Data { try await prompt(id: id, content: content) }
    /// A client without `agent-session-queue-decision-v1` cannot decide a held prompt.
    public func queueApprove(promptID: String, turnID: String, revision: UInt64) async throws -> Data { throw Self.queueDecisionUnsupported }
    public func queueDecline(promptID: String) async throws -> Data { throw Self.queueDecisionUnsupported }
    nonisolated static var queueDecisionUnsupported: AgentSessionRemoteError {
        AgentSessionRemoteError(code: "agent_session.queue_decision_unsupported", message: "Update cmux on that machine to approve held messages.")
    }
    /// A daemon without `agent-session-children-v1` lists none.
    public func children() async throws -> Data { Data(#"{"sessions":[]}"#.utf8) }
    /// A daemon without `agent-session-presence-v1` shows no one: typing and view go nowhere.
    public func typing(_ on: Bool) async throws {}
    public func view(_ visible: Bool) async throws {}
    public func view(_ visible: Bool, attending: Bool?, seenSeq: UInt64?) async throws -> Data {
        try await view(visible)
        return Data("{}".utf8)
    }
    /// A daemon without `agent-session-settings-v1` changes nothing: the pick says so.
    public func setModel(_ modelId: String) async throws -> Data { throw Self.settingsUnsupported }
    public func setMode(_ modeId: String) async throws -> Data { throw Self.settingsUnsupported }
    public func setConfig(id configId: String, value: String) async throws -> Data { throw Self.settingsUnsupported }
    public func context() async throws -> Data { throw Self.contextUnsupported }
    public func setContextOverride(scope: String, text: String?, partId: String?) async throws -> Data { throw Self.contextUnsupported }
    public func setContextOverride(scope: String, text: String?) async throws -> Data {
        try await setContextOverride(scope: scope, text: text, partId: nil)
    }
    nonisolated static var contextUnsupported: AgentSessionRemoteError {
        AgentSessionRemoteError(code: "agent_session.context_unsupported",
                                message: "Update cmux on that machine to view or edit this chat's context.")
    }
    nonisolated static var settingsUnsupported: AgentSessionRemoteError {
        AgentSessionRemoteError(code: "agent_session.settings_unsupported",
                                message: "update cmux on that machine to change this chat's model, mode or options from here")
    }
    /// A daemon without `agent-session-login-v1` offers no sign-in.
    public func servesLogin() async -> Bool { false }
    /// A daemon without `agent-session-fork-v1` forks nothing there.
    public func servesFork() async -> Bool { false }
    public func servesLiveFork() async -> Bool { false }
    public func fork(throughSeq: Int?) async throws -> Data {
        throw AgentSessionRemoteError(code: "agent_session.fork_unsupported", message: "Update cmux on that machine to fork this chat there.")
    }
    /// A daemon without `agent-session-side-v1` opens no side chat there.
    public func servesSide() async -> Bool { false }
    public func side(throughSeq: Int?, prompt: String?, promptID: String) async throws -> Data {
        throw AgentSessionRemoteError(code: "agent_session.fork_unsupported", message: "Update cmux on that machine to open a side chat there.")
    }
    public func login(_ op: String, _ fields: [String: String]) async throws -> Data {
        Data(#"{"refused":{"reason":"unsupported"}}"#.utf8)
    }
    /// A daemon without `agent-session-host-call-v1` sends no call to answer.
    public func hostReply(callID: UInt64, result: Data?, errorCode: String?, errorMessage: String?) async throws {}
    /// A daemon without `agent-session-btw-v1` asks no side question.
    public func btw(_ question: String) async throws -> Data {
        throw AgentSessionRemoteError(code: "agent_session.btw_unsupported", message: "Update cmux on that machine to ask a side question here.")
    }
    /// Older daemons have no host media command; callers turn this into a refused image.
    public func media(path: String) async throws -> Data {
        throw AgentSessionRemoteError(code: "agent_session.media_unsupported", message: "the daemon does not serve agent session media")
    }
    /// Older daemons read no video ranges; the pane then says the video can't play here.
    public func mediaRange(path: String, offset: Int, length: Int, handle: String?) async throws -> Data {
        throw AgentSessionRemoteError(code: "agent_session.media_unsupported", message: "the daemon does not serve video ranges")
    }
}

/// A page request: forward from `afterSeq`, or the newest `limit` before `beforeSeq`.
public nonisolated struct AgentSessionPage: Sendable, Equatable {
    public var afterSeq: UInt64?
    public var beforeSeq: UInt64?
    public var limit: Int?
    public var kinds: [String]?
    /// The page's byte budget (the pane's `maxBytes`), sent where the daemon serves
    /// `agent-session-page-bytes-v1`; nil leaves acpmux's default.
    public var maxBytes: Int?
    /// The page's `_acpmux/watch` read: the wire answers it as a sessions list, so the page never
    /// gets its records. Never sent to the daemon.
    public var listing: Bool

    public init(afterSeq: UInt64? = nil, beforeSeq: UInt64? = nil, limit: Int? = nil, kinds: [String]? = nil,
                maxBytes: Int? = nil, listing: Bool = false) {
        self.afterSeq = afterSeq
        self.beforeSeq = beforeSeq
        self.limit = limit
        self.kinds = kinds
        self.maxBytes = maxBytes
        self.listing = listing
    }
}

/// What the daemon pushes for an attachment.
public nonisolated enum AgentSessionRemoteEvent: Sendable, Equatable {
    /// One acpmux record (`eventStream` form).
    case record(Data)
    /// A permission request acpmux announced (`_acpmux/permission_pending` params).
    case permission(Data)
    /// The session's status or queue changed (`_acpmux/session_changed` params).
    case changed(Data)
    /// Who is in the chat now (`_acpmux/presence` params, the whole set on every change).
    case presence(Data)
    /// An agent in the chat asks this app for one operation on the chat's own place here
    /// (`{callId, operation, params}`, `agent-session-host-call-v1`, cmux#66086); the wire checks
    /// it against ``CloudCallerPolicy`` and answers with ``AgentSessionRemoteClient/hostReply``.
    case hostCall(Data)
    /// The attachment ended (`lagged`, `overflow`, `acpmux_closed`, `detached`, or the daemon
    /// connection dropped); the page reconnects and replays from the newest seq it holds.
    case closed(String)
}

@concurrent
private nonisolated func extractPromptTextOffMain(_ content: Data) async throws -> String {
    guard let blocks = try JSONSerialization.jsonObject(with: content) as? [[String: Any]],
          let text = RemoteAcpmuxWire.text(blocks) else {
        throw AgentSessionRemoteError(code: "agent_session.content_unsupported", message: "Update cmux on that machine to send attachments.")
    }
    return text
}
