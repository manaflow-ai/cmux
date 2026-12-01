public import CmuxHomeCore
public import CmuxNextDaemon
public import Foundation
import CmuxNextCompat

/// The shared Home core's `HomeSource` over the local daemon's conversation
/// owner (`local-conversations-v1`, plans/cmux-next/home-mac.md 1). The owner
/// is the daemon; this adapter only reads its replies and events and sends
/// typed ops with the intent's idempotency key. `HomeService` feeds the
/// owner's events (side events and connection changes) through `publish`.
public nonisolated final class DaemonHomeSource: HomeSource {
    private struct State {
        var continuations: [UUID: AsyncStream<HomeEvent>.Continuation] = [:]
        var connection: DaemonConnection?
        /// Where the agents of this owner's Chief are read (``agentSessions(_:of:)``); nil before a connection.
        var agents: HomeAgentSessionReader?
        var lastEvent: [HomeEvent] = []
        /// The inbox reads (`rereadInbox`): one runs, another is due after it.
        var inboxReads = HomeReadQueue()
    }
    private let state = Mutex(State())
    /// Per subscriber. A subscriber that falls this far behind loses the
    /// oldest events; the store sees the revision gap and refetches.
    private static let eventBuffer = 1024

    /// The local user: the only `me` of the local owner.
    public let me: Participant
    /// Fetched attachment variants, one file per hash and variant.
    let attachmentCache: URL
    /// Most bytes `attachmentCache` keeps; least recently used files go first.
    let attachmentCacheLimit: Int
    /// The Chief's subagents (`a<n>`) that have a session on its acpmux, and when each session began, read on the
    /// main actor; an observable read, so ``agentStarts()`` yields each change. The app passes its Chief's lane watch.
    let startedAgents: @MainActor @Sendable () -> HomeAgentStarts

    public init(me: Participant, attachmentCache: URL = DaemonHomeSource.defaultAttachmentCache,
         attachmentCacheLimit: Int = DaemonHomeSource.defaultAttachmentCacheLimit,
         startedAgents: @escaping @MainActor @Sendable () -> HomeAgentStarts = { HomeAgentStarts() }) {
        self.me = me
        self.startedAgents = startedAgents
        self.attachmentCache = attachmentCache
        self.attachmentCacheLimit = attachmentCacheLimit
    }

    // MARK: Fed by HomeService (main actor)

    /// A new connection (or none): the stream restarts with `.connection`
    /// and, when online, the full inbox.
    /// - Parameters:
    ///   - connection: The owner's connection; nil when it went away.
    ///   - chiefHome: The home of the Chief whose conversations this owner holds: its spawn records and
    ///     acpmux say where its agents run.
    public func connectionChanged(_ connection: DaemonConnection?, chiefHome: ChiefHome? = nil) {
        let agents = chiefHome.map { HomeAgentSessionReader(home: $0) }
        state.withLock {
            $0.connection = connection
            $0.agents = agents
        }
        guard connection != nil else {
            publish(.connection(.offline(since: Date())))
            return
        }
        publish(.connection(.online))
        // The same serial read as an event's reread, so an older reply never
        // replaces a newer inbox (the Chief conversation created meanwhile).
        rereadInbox()
    }

    /// Where the Chief's agents `peers` run now (its spawn records and acpmux, ``HomeAgentSessionReader``);
    /// none before the owner connected with its Chief home.
    public func agentSessions(_ peers: [String], of conversation: ConversationID) async -> [HomeAgentSessionRef] {
        guard let agents = state.withLock({ $0.agents }) else { return [] }
        return await agents.read(peers)
    }

    /// The Chief's subagents with a session on its acpmux (``startedAgents``, read on the main actor and
    /// observed): a queued agent that starts shows here first, with no word in the chat. Only the newest set waits.
    public func agentStarts() async -> AsyncStream<HomeAgentStarts> {
        let (stream, continuation) = AsyncStream.makeStream(of: HomeAgentStarts.self, bufferingPolicy: .bufferingNewest(1))
        let read = startedAgents
        // task-owner: ends with the reader (onTermination); event-driven (Observation)
        let reader = Task {
            for await starts in ObservationStream(read) { continuation.yield(starts) }
            continuation.finish()
        }
        continuation.onTermination = { _ in reader.cancel() }
        return stream
    }

    public func publish(_ event: HomeEvent) {
        let targets = state.withLock { state -> [AsyncStream<HomeEvent>.Continuation] in
            // Replay keeps the connection and the newest inbox only (`home_source.replayKeep`).
            let replay: ReplayReply = homeSourceRule("replayKeep",
                                                     ReplayRequest(kept: state.lastEvent.map(Self.replayKind), event: Self.replayKind(event)),
                                                     fallback: ReplayReply(keep: Array(state.lastEvent.indices), append: false))
            if replay.append || replay.keep.count != state.lastEvent.count {
                state.lastEvent = replay.keep.compactMap { state.lastEvent.indices.contains($0) ? state.lastEvent[$0] : nil }
                    + (replay.append ? [event] : [])
            }
            return Array(state.continuations.values)
        }
        for target in targets { target.yield(event) }
    }

    /// One owner event (`conversation-changed`) as Home core events. A
    /// conversation's own head (`conversation`: it was created, renamed or
    /// imported) goes to the store as it is. An event of a conversation the
    /// caller has no head for (another client, such as the Chief's brain
    /// host, created it after this connection's inbox read) reads the
    /// owner's inbox again, so the store always learns the conversation:
    /// without it Home shows no Chief and its first send goes nowhere
    /// (cx-ebm.55).
    public func publish(_ event: ConversationEvent, summary: CmuxNextDaemon.ConversationSummary?) {
        switch event.change {
        case .message(let message), .messageUpdated(let message):
            publish(.message(HomeCoreMapping.message(message), rev: event.rev))
        case .conversation(let head):
            publish(.conversationChanged(HomeCoreMapping.summary(head), stream: .conversation(ConversationID(head.id)),
                                         rev: event.rev))
            if summary == nil { rereadInbox() }
            return
        case .readCursor, .unknown:
            break
        }
        if let summary {
            publish(.conversationChanged(HomeCoreMapping.summary(summary), stream: .conversation(ConversationID(summary.id)),
                                         rev: event.rev))
        } else {
            rereadInbox()
        }
    }

    /// Reads the owner's inbox and publishes it; one read at a time, and a
    /// request made during a read runs one more read after it.
    private func rereadInbox() {
        let start = state.withLock { $0.inboxReads.step(.request) }
        guard start else { return }
        // task-owner: one inbox read (and at most one more); ends with its reply
        Task { [weak self] in
            while let self {
                if let inbox = try? await inbox() { publish(.inbox(inbox)) }
                let again = state.withLock { $0.inboxReads.step(.finished(stale: false)) }
                if !again { return }
            }
        }
    }

    // MARK: HomeSource

    public func events() async -> AsyncStream<HomeEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<HomeEvent>.makeStream(bufferingPolicy: .bufferingNewest(Self.eventBuffer))
        let replay = state.withLock { state -> [HomeEvent] in
            state.continuations[id] = continuation
            return state.lastEvent
        }
        let first: FirstReply = homeSourceRule("replayFirst", FirstRequest(kept: replay.count),
                                               fallback: FirstReply(connecting: replay.isEmpty))
        for event in first.connecting ? [.connection(.connecting)] + replay : replay { continuation.yield(event) }
        continuation.onTermination = { [weak self] _ in
            guard let self else { return }
            state.withLock { _ = $0.continuations.removeValue(forKey: id) }
        }
        return stream
    }

    func requireConnection() throws -> DaemonConnection {
        guard let connection = state.withLock({ $0.connection }) else { throw HomeRejection.ownerUnreachable }
        return connection
    }

    /// The connection for a write: without one nothing is sent
    /// (`HomeOwnerOffline`), so the store keeps the send waiting for the
    /// owner instead of counting it as possibly delivered.
    func requireOwner() throws -> DaemonConnection {
        guard let connection = state.withLock({ $0.connection }) else { throw HomeOwnerOffline() }
        return connection
    }

    public func inbox() async throws -> InboxSnapshot {
        let list = try await Self.mapped { try await ConversationClient(self.requireConnection()).list() }
        let rev: RevReply = homeSourceRule("inboxRev", RevRequest(revs: list.map(\.rev)),
                                           fallback: RevReply(rev: list.map(\.rev).max() ?? 0))
        return InboxSnapshot(me: me, conversations: list.map(HomeCoreMapping.summary), rev: rev.rev)
    }

    public func snapshot(of conversation: ConversationID, tail: Int) async throws -> ConversationPage {
        let page = try await Self.mapped {
            try await ConversationClient(self.requireConnection()).snapshot(conversation.rawValue, tail: Self.limits(tail: tail).tail ?? 1)
        }
        return HomeCoreMapping.conversationPage(page)
    }

    public func historyPage(of conversation: ConversationID, before beforeSeq: Seq, limit: Int) async throws -> HistoryPage {
        let page = try await Self.mapped {
            try await ConversationClient(self.requireConnection())
                .historyPage(conversation.rawValue, before: beforeSeq, limit: Self.limits(limit: limit).limit ?? 1)
        }
        return HomeCoreMapping.historyPage(messages: page.messages, threads: page.threads)
    }

    /// The owner's thread read; a daemon from before `conversation-thread-v1` scans history.
    public func thread(of conversation: ConversationID, root: MessageID, after afterSeq: Seq, limit: Int) async throws -> ThreadPage {
        let connection = try requireConnection()
        guard await connection.identity?.supports(DaemonCapability.conversationThread.rawValue) == true else {
            return try await scanThread(of: conversation, root: root, after: afterSeq, limit: limit)
        }
        let page = try await Self.mapped {
            try await ConversationClient(connection).thread(conversation.rawValue, root: root.rawValue, after: afterSeq, limit: limit)
        }
        return HomeCoreMapping.threadPage(page)
    }

    public func history(of conversation: ConversationID, before beforeSeq: Seq, limit: Int) async throws -> [Message] {
        try await Self.mapped {
            try await ConversationClient(self.requireConnection())
                .history(conversation.rawValue, before: beforeSeq, limit: Self.limits(limit: limit).limit ?? 1)
        }.map { HomeCoreMapping.message($0) }
    }

    /// `conversation-link-resolve` (conversation-tree-v1): the daemon's seq, thread root and path for a message link.
    public func resolveLink(conversation: ConversationID, message: MessageID) async throws -> HomeLinkTarget? {
        let link: LinkReply = homeSourceRule("linkUrl", LinkRequest(conversation: conversation.rawValue, message: message.rawValue),
                                             fallback: LinkReply(url: "cmux://conversation/\(conversation.rawValue)/message/\(message.rawValue)"))
        let url = link.url
        let target = try await Self.mapped { try await ConversationClient(self.requireConnection()).resolveLink(url) }
        return HomeLinkTarget(seq: target.message?.seq, threadRoot: target.threadRoot.map { MessageID($0) },
                              path: target.path.map { MessageID($0) })
    }

    public func submit(_ intent: HomeIntent) async throws -> HomeOpResult {
        // Typing is never stored (the owner's typing frame, not an op); a local channel cannot
        // invite (`home_source.submitRoute`).
        switch (Self.route(intent.op), intent.op) {
        case let (.refuse(reason), _):
            throw HomeRejection.invalid(reason)
        case let (.typing, .setTyping(conversation, on)):
            try await Self.mapped {
                try await ConversationClient(self.requireConnection()).typing(conversation.rawValue, actor: me.id.rawValue, on: on)
            }
            return HomeOpResult(rev: 0, conversation: conversation)
        case let (.channel, .createGroup(title, participants, _)):
            return try await createChannel(title: title, participants: participants, key: intent.key)
        default:
            break
        }
        guard let mapped = HomeCoreMapping.op(intent.op, key: intent.key) else {
            throw HomeRejection.invalid("unsupported_on_local_owner")
        }
        let request = ConversationOpRequest(conversation: mapped.conversation, idempotencyKey: intent.key.rawValue,
                                            transaction: ClientTransactionID(rawValue: intent.key.rawValue), op: mapped.op)
        let connection = try requireOwner()
        let result = try await Self.mapped { try await ConversationClient(connection).op(request) }
        // A daemon from before conversation-threads-v1 does not move the
        // sender's cursor: move it here, so my own sends never count as unread.
        let send: Bool = if case .sendMessage = intent.op { true } else { false }
        if send {
            let threads = await connection.identity?.supports(DaemonCapability.conversationThreads.rawValue) == true
            let through: ReadThroughReply = homeSourceRule(
                "readThrough", ReadThroughRequest(send: send, seq: result.seq, replayed: result.replayed, threads: threads),
                fallback: ReadThroughReply(seq: nil))
            if let seq = through.seq { readThrough(seq, in: mapped.conversation, on: connection) }
        }
        return HomeOpResult(rev: result.rev, replayed: result.replayed, conversation: ConversationID(mapped.conversation))
    }

    public func search(_ query: String, limit: Int) async throws -> [HomeSearchHit] {
        let response = try await Self.mapped {
            try await self.requireConnection().request(ConversationSearchRequest(query: query, limit: Self.limits(searchLimit: limit).searchLimit ?? 1))
        }
        // The hit as a message whose one part is its snippet (`mapping.searchHits`).
        let hits = response.hits.map { hit in
            SearchHitRow(conversation: hit.conversation, seq: hit.seq, messageID: hit.messageID, author: hit.author,
                         createdAt: hit.createdAt, snippet: hit.snippet)
        }
        let fallback = hits.map { hit in
            SearchHitReply.Hit(conversation: hit.conversation, message:
                Message(id: MessageID(hit.messageID), conversation: ConversationID(hit.conversation), seq: hit.seq,
                        clientMessageID: IdempotencyKey(hit.messageID), author: ParticipantID(hit.author),
                        parts: [.text(hit.snippet)], createdAt: HomeCoreMapping.date(hit.createdAt) ?? .distantPast))
        }
        let reply: SearchHitReply = HomeCoreMapping.mappingRule("searchHits", SearchHitRequest(hits: hits),
                                                                fallback: SearchHitReply(hits: fallback))
        return reply.hits.map { HomeSearchHit(conversation: ConversationID($0.conversation), message: $0.message, highlights: []) }
    }

    public func resolve(_ contact: ContactAddress) async throws -> ContactResolution {
        // Invites need the cloud owner; the local owner only knows local participants.
        .invitable(contact)
    }

    /// The owner's refusals as `HomeRejection`: a reject is final, a lost
    /// connection leaves the outcome open (the store resends the same key).
    static func mapped<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let rejection as HomeRejection {
            throw rejection
        } catch DaemonError.command(_, let message, let code, _, _)
                    where code == "conversation_rejected" || code == "attachment_rejected" {
            throw HomeRejection.invalid(message)

        } catch DaemonError.notConnected {
            throw HomeRejection.ownerUnreachable
        } catch {
            throw HomeRejection.indeterminate
        }
    }

    // MARK: home_source wire

    private enum ReplayKind: String, Encodable { case connection, inbox, other }
    private struct ReplayRequest: Encodable { var kept: [ReplayKind]; var event: ReplayKind }
    private struct ReplayReply: Decodable { var keep: [Int]; var append: Bool }
    private struct FirstRequest: Encodable { var kept: Int }
    private struct FirstReply: Decodable { var connecting: Bool }
    private struct RevRequest: Encodable { var revs: [UInt64] }
    private struct RevReply: Decodable { var rev: UInt64 }
    private struct LinkRequest: Encodable { var conversation: String; var message: String }
    private struct LinkReply: Decodable { var url: String }
    private struct ReadThroughRequest: Encodable { var send: Bool; var seq: Seq?; var replayed: Bool; var threads: Bool }
    private struct ReadThroughReply: Decodable { var seq: Seq? }
    private struct SubmitRequest: Encodable { var kind: String; var invites: Int }
    private struct Limits: Codable { var tail: Int?; var limit: Int?; var searchLimit: Int? }
    private struct SearchHitRow: Encodable {
        var conversation: String
        var seq: Seq
        var messageID: String
        var author: String
        var createdAt: String?
        var snippet: String

        private enum CodingKeys: String, CodingKey {
            case conversation, seq, author, snippet
            case messageID = "message_id"
            case createdAt = "created_at"
        }
    }
    private struct SearchHitRequest: Encodable { var hits: [SearchHitRow] }
    private struct SearchHitReply: Decodable {
        struct Hit: Decodable { var conversation: String; var message: Message }
        var hits: [Hit]
    }

    /// Where `submit` sends an intent.
    enum SubmitRoute: Equatable, Decodable {
        case typing, channel, op
        case refuse(String)

        private enum Keys: String, CodingKey { case route, reason }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: Keys.self)
            switch try container.decode(String.self, forKey: .route) {
            case "typing": self = .typing
            case "channel": self = .channel
            case "refuse": self = .refuse(try container.decodeIfPresent(String.self, forKey: .reason) ?? "unsupported_on_local_owner")
            default: self = .op
            }
        }
    }

    private static func replayKind(_ event: HomeEvent) -> ReplayKind {
        switch event {
        case .connection: .connection
        case .inbox: .inbox
        default: .other
        }
    }

    /// `home_source.submitRoute` for `op`; a failed call sends it as an owner op.
    static func route(_ op: HomeOp) -> SubmitRoute {
        let request: SubmitRequest = switch op {
        case .setTyping: SubmitRequest(kind: "setTyping", invites: 0)
        case let .createGroup(_, _, invites): SubmitRequest(kind: "createGroup", invites: invites.count)
        default: SubmitRequest(kind: "other", invites: 0)
        }
        return homeSourceRule("submitRoute", request, fallback: .op)
    }

    /// The owner's read limits, clamped (`mapping.requestLimits`).
    private static func limits(tail: Int? = nil, limit: Int? = nil, searchLimit: Int? = nil) -> Limits {
        let asked = Limits(tail: tail, limit: limit, searchLimit: searchLimit)
        return HomeCoreMapping.mappingRule("requestLimits", asked, fallback: Limits(tail: tail.map { min(max($0, 1), 500) },
                                                                                  limit: limit.map { min(max($0, 1), 500) },
                                                                                  searchLimit: searchLimit.map { min(max($0, 1), 100) }))
    }
}
