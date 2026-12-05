public import CmuxNextDaemon
import Foundation
public import Observation
import os

/// One open local conversation: the confirmed mirror (written only by the
/// owner's changes) plus the intent log of unconfirmed sends
/// (OWNERSHIP-PRINCIPLES.md "Clients are projections"). The visible transcript
/// is `mirror.tail` followed by `log.entries`; older history is paged from the
/// owner on demand and never kept here.
@Observable @MainActor
public final class HomeConversationSession {
    enum Change {
        /// Confirmed messages appended at the end (after the previous tail).
        case appended([ConversationMessage])
        case updated(ConversationMessage)
        /// A send was added, acknowledged, settled into a confirmed message, or failed.
        case pendingChanged
        case typing(Set<String>)
        /// The mirror was replaced (a gap or a reconnect): reload from the tail.
        case reset
    }

    let id: String
    public private(set) var mirror: ConversationMirror?
    public private(set) var log = ConversationIntentLog()
    /// Participants typing now (ephemeral, from `conversation-typing`).
    public private(set) var typing: Set<String> = []
    /// Observers by token (each window showing this conversation has one).
    @ObservationIgnored private var observers: [UInt64: (Change) -> Void] = [:]
    @ObservationIgnored private var nextObserver: UInt64 = 0
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Events that arrived while a snapshot was loading; applied after it when
    /// newer than the snapshot (so a change committed during the read is kept).
    /// `rules.buffered` lists them by index.
    @ObservationIgnored private var buffered: [ConversationEvent] = []
    /// What `mapping.sessionStep` decides on: the read in flight, the buffered events, who types.
    @ObservationIgnored private var rules = SessionRules()
    @ObservationIgnored private let logger = Logger(subsystem: "com.cmuxterm.app.next", category: "home")

    public init(id: String) {
        self.id = id
    }

    /// Adds an observer; returns the token that removes it.
    func observe(_ handler: @escaping (Change) -> Void) -> UInt64 {
        nextObserver += 1
        observers[nextObserver] = handler
        return nextObserver
    }

    func removeObserver(_ token: UInt64) {
        observers[token] = nil
    }

    /// A window shows it, or a send waits for (or failed on) the owner: it stays live
    /// (``HomeLiveSessions``) however many other conversations open after it.
    public var isHeld: Bool { !observers.isEmpty || !log.isEmpty }

    private func emit(_ change: Change) {
        for observer in observers.values { observer(change) }
    }

    /// Fetches the snapshot (first open, a gap, a reconnect). Events that
    /// arrive meanwhile with a revision at or below the snapshot are stale.
    public func load(from connection: DaemonConnection, tail: Int = 200, then resend: (@MainActor () -> Void)? = nil) {
        loading?.cancel()
        _ = step(.load)
        let id = id
        // task-owner: one conversation-snapshot read; ends with its reply
        loading = Task { [weak self] in
            do {
                let snapshot = try await ConversationClient(connection).snapshot(id, tail: tail)
                guard let self, !Task.isCancelled else { return }
                // Never move back to an older revision than the mirror already has; then the
                // buffered events newer than it, the log settled, a reset and the resend.
                _ = step(.loaded(rev: snapshot.conversation.rev), snapshot: snapshot, resend: resend)
            } catch {
                guard let self else { return }
                _ = step(.loadFailed)
                logger.error("conversation-snapshot \(id, privacy: .public): \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Applies one owner event. Returns false when it showed a gap (the
    /// caller reloads the snapshot).
    public func apply(_ event: ConversationEvent) -> Bool {
        step(.event(event), incoming: event)
    }

    public func setTyping(_ participant: String, on: Bool) {
        _ = step(.setTyping(participant: participant, on: on))
    }

    // MARK: Session rules

    /// One `mapping.sessionStep`, its effects run in order. Returns `apply`'s answer.
    private func step(_ input: SessionInput, incoming: ConversationEvent? = nil, snapshot: ConversationSnapshot? = nil,
                      resend: (@MainActor () -> Void)? = nil) -> Bool {
        var state = rules
        state.mirrorRev = mirror?.rev
        state.typing = typing.sorted()
        let request = SessionStepRequest(state: state, event: input.wire(index: buffered.count))
        let fallback = SessionStepReply(state: SessionRules(buffered: state.buffered, typing: state.typing), effects: [], accepted: false)
        let reply: SessionStepReply = HomeCoreMapping.mappingRule("sessionStep", request, fallback: fallback)
        // The events this step drains (a finished read) or buffers (a read in flight).
        let pending = buffered
        if reply.state.buffered.isEmpty {
            buffered.removeAll()
        } else if case .event = input, reply.state.buffered.count > pending.count, let incoming {
            buffered.append(incoming)
        }
        rules = SessionRules(loading: reply.state.loading, buffered: reply.state.buffered, typing: [])

        var applied: ConversationChange?
        var settleFollows = false
        var settledAny = false
        func flush() {
            if settledAny { emit(.pendingChanged) }
            settledAny = false
        }
        for effect in reply.effects {
            switch effect {
            case .adoptSnapshot:
                guard let snapshot else { continue }
                if mirror == nil { mirror = ConversationMirror(snapshot: snapshot) } else { mirror?.reset(snapshot) }
                typing.removeAll()
            case .applyToMirror(let index):
                flush()
                applied = nil
                let event = index.flatMap { pending.indices.contains($0) ? pending[$0] : nil } ?? incoming
                guard var current = mirror, let event else { continue }
                if case .applied(let change) = current.apply(event) { applied = change }
                mirror = current
                settleFollows = true
            case .settle:
                guard let mirror else { continue }
                let settled = log.settle(against: mirror)
                // An applied event's settle shows the pending change after its rows; the read's
                // last settle shows with its reset.
                if settleFollows { settledAny = !settled.isEmpty }
                settleFollows = false
            case .appended:
                if case .message(let message) = applied { emit(.appended([message])) }
            case .updated:
                if case .messageUpdated(let message) = applied { emit(.updated(message)) }
            case .reset:
                flush()
                emit(.reset)
            case .typing(let participants):
                typing = Set(participants)
                emit(.typing(typing))
            case .resend:
                flush()
                resend?()
            case .logFailure, .other:
                break
            }
        }
        flush()
        return reply.accepted
    }

    // MARK: Intents

    public func addPending(_ send: PendingConversationSend) {
        if log.add(send) { emit(.pendingChanged) }
    }

    /// The owner's reply settles the intent only; the mirror is written by the
    /// owner's events alone. The pending bubble stays until the mirror reaches
    /// the acknowledged revision, so it never blinks out or shows twice.
    public func acknowledge(_ clientMsgID: String, result: ConversationOpResult) {
        log.acknowledge(clientMsgID, rev: result.rev)
        if let mirror { log.settle(against: mirror) }
        emit(.pendingChanged)
    }

    public func reject(_ clientMsgID: String, reason: String) {
        log.reject(clientMsgID, reason: reason)
        emit(.pendingChanged)
    }

    public func retry(_ clientMsgID: String) -> PendingConversationSend? {
        defer { emit(.pendingChanged) }
        return log.retry(clientMsgID)
    }
}

// MARK: mapping.sessionStep wire

/// The session's state as `mapping.sessionStep` reads it; buffered events travel as stubs (their
/// revision, change kind and index in the session's `buffered`).
nonisolated struct SessionRules: Codable, Sendable {
    var mirrorRev: UInt64?
    var loading = false
    var buffered: [SessionEventStub] = []
    var typing: [String] = []
}

nonisolated struct SessionEventStub: Codable, Sendable {
    struct Change: Codable, Sendable { var kind: String }
    var rev: UInt64
    var change: Change
    /// The event's place in `buffered`; nil: the event being applied.
    var index: Int?

    init(_ event: ConversationEvent, index: Int?) {
        rev = event.rev
        switch event.change {
        case .message: change = Change(kind: "message")
        case .messageUpdated: change = Change(kind: "messageUpdated")
        default: change = Change(kind: "other")
        }
        self.index = index
    }
}

private nonisolated enum SessionInput {
    case load
    case loaded(rev: UInt64)
    case loadFailed
    case event(ConversationEvent)
    case setTyping(participant: String, on: Bool)

    /// The wire input; an event is stubbed at `index` (where it is buffered, if it is).
    func wire(index: Int) -> SessionInputWire {
        switch self {
        case .load: SessionInputWire(kind: "load")
        case .loaded(let rev): SessionInputWire(kind: "loaded", rev: rev)
        case .loadFailed: SessionInputWire(kind: "loadFailed")
        case .event(let event): SessionInputWire(kind: "event", event: SessionEventStub(event, index: index))
        case let .setTyping(participant, on): SessionInputWire(kind: "setTyping", participant: participant, on: on)
        }
    }
}

private nonisolated struct SessionInputWire: Encodable {
    var kind: String
    var rev: UInt64?
    var event: SessionEventStub?
    var participant: String?
    var on: Bool?
}

private nonisolated struct SessionStepRequest: Encodable {
    var state: SessionRules
    var event: SessionInputWire
}

private nonisolated struct SessionStepReply: Decodable {
    var state: SessionRules
    var effects: [SessionEffect]
    var accepted: Bool
}

private nonisolated enum SessionEffect: Decodable {
    case adoptSnapshot
    case applyToMirror(index: Int?)
    case settle
    case appended
    case updated
    case reset
    case typing([String])
    case resend
    case logFailure
    case other

    private enum Keys: String, CodingKey { case kind, event, participants }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        switch try container.decode(String.self, forKey: .kind) {
        case "adoptSnapshot": self = .adoptSnapshot
        case "applyToMirror": self = .applyToMirror(index: try container.decodeIfPresent(SessionEventStub.self, forKey: .event)?.index)
        case "settle": self = .settle
        case "appended": self = .appended
        case "updated": self = .updated
        case "reset": self = .reset
        case "typing": self = .typing(try container.decodeIfPresent([String].self, forKey: .participants) ?? [])
        case "resend": self = .resend
        case "logFailure": self = .logFailure
        default: self = .other
        }
    }
}
