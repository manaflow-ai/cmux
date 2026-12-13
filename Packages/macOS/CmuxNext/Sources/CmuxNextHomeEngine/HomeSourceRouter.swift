public import CmuxHomeCore
public import Foundation
import CmuxNextCompat
internal import CmuxNextHomeModel

/// One Home inbox over two owners: the local daemon's conversations and the
/// cloud's (`ConversationSummary.owner`). It routes each read and op to the
/// owner of its conversation and leaves every value as that owner sent it;
/// conversation streams pass through unchanged.
///
/// The two owners' inbox streams are separate logs with unrelated
/// revisions, so the merged `.inbox` stream gets its own: one per inbox
/// event this router publishes (the store only needs them dense and
/// increasing). The connection is the local daemon's, which carries both.
///
/// The bookkeeping (owners, the merged connection, the restamped revisions,
/// `submit`'s routing) is Rust's `inbox.router_*` (cmux-home-rules
/// `inbox/router.rs`); this class keeps the streams, the payloads and the calls.
public nonisolated final class HomeSourceRouter: HomeSource {
    private struct State {
        var continuations: [UUID: AsyncStream<HomeEvent>.Continuation] = [:]
        var lastInbox: HomeEvent?
        var started = false
        /// Owners, cloud listing, revisions, cloud account, local
        /// participants and connections, as `inbox.router_step` keeps them.
        var rules = HomeRouterRules.State()
    }

    private let state = Mutex(State())

    /// The router is a second subscriber, so its queue must stay bounded too;
    /// cloud page events can contain hundreds of messages.
    private static let eventBuffer = 128
    let local: any HomeSource
    let cloud: CloudHomeSource
    // task-owner: one consumer per child stream, cancelled with the router
    private let consumers = Mutex<[Task<Void, Never>]>([])

    public init(local: any HomeSource, cloud: CloudHomeSource) {
        self.local = local
        self.cloud = cloud
    }

    deinit {
        for task in consumers.withLock({ $0 }) { task.cancel() }
    }

    // MARK: HomeSource

    public func events() async -> AsyncStream<HomeEvent> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<HomeEvent>.makeStream(bufferingPolicy: .bufferingNewest(Self.eventBuffer))
        let start = state.withLock { state -> Bool in
            state.continuations[id] = continuation
            let replay = [.connection(state.rules.lastConnection.map(HomeRouterRules.connection) ?? .connecting)] + (state.lastInbox.map { [$0] } ?? [])
            for event in replay { continuation.yield(event) }
            defer { state.started = true }
            return !state.started
        }
        continuation.onTermination = { [weak self] _ in
            // Never take the state lock here: the stream may run this under its
            // own lock while `publish` yields under the state lock (a deadlock).
            // task-owner: one removal; ends at once
            Task { [weak self] in self?.state.withLock { _ = $0.continuations.removeValue(forKey: id) } }
        }
        if start { await startConsuming() }
        return stream
    }

    public func inbox() async throws -> InboxSnapshot {
        let localInbox = try await local.inbox()
        // Refreshes what the cloud source knows; a cloud failure must not hide local conversations.
        _ = try? await cloud.inbox()
        // The cloud part is read under the lock that stamps the merged revision,
        // so no cloud inbox event published in between carries a lower one.
        return state.withLock { merged(local: localInbox, cloud: cloud.currentInbox().conversations, &$0) }
    }

    public func snapshot(of conversation: ConversationID, tail: Int) async throws -> ConversationPage {
        let page = try await source(for: conversation).snapshot(of: conversation, tail: tail)
        state.withLock { _ = HomeRouterRules.step(&$0.rules, .pageOwner(id: conversation.rawValue, owner: page.conversation.owner)) }
        return page
    }

    public func history(of conversation: ConversationID, before beforeSeq: Seq, limit: Int) async throws -> [Message] {
        try await source(for: conversation).history(of: conversation, before: beforeSeq, limit: limit)
    }

    public func historyPage(of conversation: ConversationID, before beforeSeq: Seq, limit: Int) async throws -> HistoryPage {
        try await source(for: conversation).historyPage(of: conversation, before: beforeSeq, limit: limit)
    }

    public func thread(of conversation: ConversationID, root: MessageID, after afterSeq: Seq, limit: Int) async throws -> ThreadPage {
        try await source(for: conversation).thread(of: conversation, root: root, after: afterSeq, limit: limit)
    }

    public func resolveLink(conversation: ConversationID, message: MessageID) async throws -> HomeLinkTarget? {
        try await source(for: conversation).resolveLink(conversation: conversation, message: message)
    }

    /// Ops on a conversation go to its owner. Ops that create or invite name
    /// no conversation and only the cloud has them, except `createGroup` of
    /// local participants only (none, or the Chief and the local user): a
    /// local channel. `createChief` stays with the local owner, which
    /// refuses it as before.
    public func submit(_ intent: HomeIntent) async throws -> HomeOpResult {
        let toCloud: Bool
        switch state.withLock({ HomeRouterRules.route($0.rules, HomeRouterRules.Intent(intent.op), chief: DaemonHomeSource.chief.id) }) {
        case .local: toCloud = false
        case .cloud: toCloud = true
        case .byOwner(let conversation): toCloud = await owner(of: ConversationID(conversation)) == .cloud
        }
        guard toCloud else { return try await local.submit(intent) }
        let result = try await cloud.submit(intent)
        if let created = result.conversation { state.withLock { _ = HomeRouterRules.step(&$0.rules, .created(id: created.rawValue)) } }
        return result
    }

    /// Home search is local only until the cloud has `home.search`.
    public func search(_ query: String, limit: Int) async throws -> [HomeSearchHit] {
        try await local.search(query, limit: limit)
    }

    public func resolve(_ contact: ContactAddress) async throws -> ContactResolution {
        try await cloud.resolve(contact)
    }

    /// Attachments go to the owner of their conversation, like its ops. The
    /// protocol default refuses ("attachments unsupported"), so without
    /// these every photo sent to the local Chief failed "Not Delivered".
    /// cmux Cloud stores no files: its refusal is named
    /// (`cloud_attachments_unsupported`) so the composer says why.
    public func upload(_ file: AttachmentUpload) async throws -> AttachmentRef {
        let owner = await owner(of: file.conversation)
        do {
            return try await (owner == .cloud ? cloud : local).upload(file)
        } catch HomeRejection.invalid(let reason) {
            throw HomeRejection.invalid(HomeRouterRules.uploadRejection(owner: owner, reason: reason))
        }
    }

    public func acceptsLinkPreviews(in conversation: ConversationID) async -> Bool {
        await source(for: conversation).acceptsLinkPreviews(in: conversation)
    }

    public func fetch(_ ref: AttachmentRef, at location: AttachmentLocation, variant: AttachmentVariant) async throws -> URL {
        try await source(for: location.conversation).fetch(ref, at: location, variant: variant)
    }

    /// The live snapshot request goes to the conversation's owner.
    public func agentRuns(of conversation: ConversationID, window: HomeAgentRunWindow) async -> [HomeAgentRun] {
        await source(for: conversation).agentRuns(of: conversation, window: window)
    }

    /// Where the agents are: the conversation's owner reads its Chief's spawn records and acpmux.
    public func agentSessions(_ peers: [String], of conversation: ConversationID) async -> [HomeAgentSessionRef] {
        await source(for: conversation).agentSessions(peers, of: conversation)
    }

    /// The agents that start: this Mac's Chief runs them, so the local owner sees them (a cloud Chief's do not show).
    public func agentStarts() async -> AsyncStream<HomeAgentStarts> { await local.agentStarts() }

    public func requestLive(of conversation: ConversationID) async {
        await source(for: conversation).requestLive(of: conversation)
    }

    public func liveRunRows(of conversation: ConversationID, run: String, author: ParticipantID) async -> [HomeLiveRunSnapshot.Step]? {
        await source(for: conversation).liveRunRows(of: conversation, run: run, author: author)
    }

    /// A closed transcript goes to its owner; one no owner reported was
    /// never opened on the cloud, and the local owner ignores it.
    public func close(_ conversation: ConversationID) {
        if state.withLock({ $0.rules.owners[conversation.rawValue] }) == .cloud { cloud.close(conversation) } else { local.close(conversation) }
    }

    /// The merged connection: online when either owner answers (a Chief
    /// placed on a server needs no local owner, a local Chief no cloud link);
    /// else the local owner's state. An op to the owner that is down is
    /// refused at submit, as before.
    static func merged(local: HomeConnection, cloud: HomeConnection?) -> HomeConnection {
        HomeRouterRules.mergedConnection(local: local, cloud: cloud)
    }

    // MARK: Routing

    /// The owner that reported `conversation`.
    func source(for conversation: ConversationID) async -> any HomeSource {
        await owner(of: conversation) == .cloud ? cloud : local
    }

    /// The owner of `conversation`. One that no owner reported yet (a deep
    /// link or a notification before the merged inbox loads) is looked up
    /// in the cloud inbox first, so a conversation the cloud inbox lists
    /// never reaches the local daemon. One the cloud inbox does not list is
    /// local, as before the cloud existed: that includes a cloud id the
    /// signed-in account cannot see (another account's after a switch, or
    /// one not listed yet), which the local daemon refuses as unknown. The
    /// lookup records owners only: the merged inbox keeps its revisions,
    /// which only events the store receives may move.
    func owner(of conversation: ConversationID) async -> ConversationSummary.Owner {
        if let known = state.withLock({ $0.rules.owners[conversation.rawValue] }) { return known }
        let listed = (try? await cloud.inbox()) ?? cloud.currentInbox()
        return state.withLock { state in
            let effects = HomeRouterRules.step(&state.rules, .lookup(id: conversation.rawValue, listed: listed.conversations.map(\.id.rawValue)))
            for case .owner(let owner) in effects ?? [] { return owner }
            return state.rules.owners[conversation.rawValue] ?? .local
        }
    }

    private func startConsuming() async {
        let localStream = await local.events()
        let cloudStream = await cloud.events()
        let tasks = [
            Task { [weak self] in
                for await event in localStream {
                    guard let self else { return }
                    forwardLocal(event)
                }
            },
            Task { [weak self] in
                for await event in cloudStream {
                    guard let self else { return }
                    forwardCloud(event)
                }
            },
        ]
        consumers.withLock { $0 = tasks }
    }

    private func forwardLocal(_ event: HomeEvent) {
        let ruleEvent: HomeRouterRules.Event
        switch event {
        case .connection(let connection):
            ruleEvent = .localConnection(HomeRouterRules.wire(connection))
        case .inbox(let snapshot):
            // The local owner's recovery while the cloud keeps the merged connection online is
            // an `ownerRecovered` effect, so the store resends what the owner did not answer now.
            publish(event) { state in
                let cloudConversations = cloud.currentInbox().conversations
                let effects = HomeRouterRules.step(&state.rules, .localInbox(
                    conversations: snapshot.conversations.map(HomeRouterRules.Summary.init),
                    me: snapshot.me.id.rawValue, cloud: cloudConversations.map(\.id.rawValue)))
                return effects?.map { self.event(for: $0, raw: event, local: snapshot, cloud: cloudConversations) }
            }
            return
        case .conversationChanged(let summary, _, _):
            ruleEvent = .localChanged(summary: HomeRouterRules.Summary(summary), owner: summary.owner)
        default:
            ruleEvent = .localOther
        }
        publish(event) { state in
            HomeRouterRules.step(&state.rules, ruleEvent)?.map { self.event(for: $0, raw: event) }
        }
    }

    /// Cloud inbox events are restamped into the merged inbox stream; a
    /// cloud snapshot becomes a diff, so local summaries are never resent
    /// from a stale copy.
    private func forwardCloud(_ event: HomeEvent) {
        var summaries: [String: ConversationSummary] = [:]
        let ruleEvent: HomeRouterRules.Event
        switch event {
        case .connection(let connection):
            // The cloud proxy's own link: it joins the merged connection. The
            // cloud side reports its recovery as `.ownerRecovered`, which passes through.
            ruleEvent = .cloudConnection(HomeRouterRules.wire(connection))
        case .inbox(let snapshot):
            // Another account prunes the previous one's cloud owners; a lookup finds them again.
            for summary in snapshot.conversations { summaries[summary.id.rawValue] = summary }
            ruleEvent = .cloudInbox(ids: snapshot.conversations.map(\.id.rawValue), account: cloud.accountID)
        case .conversationChanged(let summary, .inbox, _):
            summaries[summary.id.rawValue] = summary
            ruleEvent = .cloudInboxChanged(id: summary.id.rawValue)
        case .conversationRemoved(let id, _):
            ruleEvent = .cloudRemoved(id: id.rawValue)
        case .conversationChanged(let summary, _, _):
            // A conversation stream event lists the conversation in the store
            // too. The cloud inbox keeps listing it while it is open, and the
            // next cloud inbox removes it once it lists it no more.
            ruleEvent = .cloudListed(id: summary.id.rawValue)
        case .conversationPage(let page):
            ruleEvent = .cloudListed(id: page.conversation.id.rawValue)
        default:
            ruleEvent = .cloudOther
        }
        publish(event) { state in
            HomeRouterRules.step(&state.rules, ruleEvent)?.map { self.event(for: $0, raw: event, summaries: summaries) }
        }
    }

    /// Call with the lock held.
    private func merged(local: InboxSnapshot, cloud: [ConversationSummary], _ state: inout State) -> InboxSnapshot {
        let effects = HomeRouterRules.step(&state.rules, .merge(local: local.conversations.map(\.id.rawValue), cloud: cloud.map(\.id.rawValue)))
        var rev = state.rules.inboxRev
        for case .inbox(let stamped) in effects ?? [] { rev = stamped }
        return InboxSnapshot(me: local.me, conversations: local.conversations + cloud, rev: rev)
    }

    /// The event an effect publishes; `raw` is the event that came in.
    private func event(for effect: HomeRouterRules.Effect, raw: HomeEvent, local: InboxSnapshot? = nil,
                       cloud: [ConversationSummary] = [], summaries: [String: ConversationSummary] = [:]) -> HomeEvent? {
        switch effect {
        case .connection(let connection): return .connection(HomeRouterRules.connection(connection))
        case .ownerRecovered: return .ownerRecovered
        case .inbox(let rev):
            guard let local else { return raw }
            return .inbox(InboxSnapshot(me: local.me, conversations: local.conversations + cloud, rev: rev))
        case .removed(let id, let rev): return .conversationRemoved(ConversationID(id), inboxRev: rev)
        case .changed(let id, let rev):
            guard let summary = summaries[id] else { return raw }
            return .conversationChanged(summary, stream: .inbox, rev: rev)
        case .passThrough: return raw
        case .owner: return nil
        }
    }

    /// Steps the rules and yields the events they name under the lock, so
    /// restamped revisions reach subscribers in order. A failed rules call is
    /// a bug (asserted in debug) and passes `raw` through.
    private func publish(_ raw: HomeEvent, _ build: (inout State) -> [HomeEvent?]?) {
        state.withLock { state in
            for event in (build(&state) ?? [raw]).compactMap({ $0 }) {
                if case .inbox = event { state.lastInbox = event }
                for continuation in state.continuations.values { continuation.yield(event) }
            }
        }
    }
}
