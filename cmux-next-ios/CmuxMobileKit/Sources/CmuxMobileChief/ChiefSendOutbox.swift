import CmuxConversationCore
import CmuxMobileModel
import CmuxMobileTransport
import Foundation
#if canImport(CmuxMobileLinkFFI)
import CmuxMobileLinkFFI
#endif

/// Chief's sends, engine refreshes and reconnects share the same backoff after
/// the first failure. Callers decide which failures are transient and when
/// to restart the count. A cloud socket also makes one earlier retry at 1 s.
enum ChiefRetryPolicy: Sendable {
    case engine, cloud

    nonisolated func delay(attempt: Int) -> Duration {
        let failures: UInt32
        switch self {
        case .engine:
            // Engine attempts start at zero. Rust counts failed reads from one.
            failures = UInt32(clamping: UInt(max(0, attempt)) + 1)
        case .cloud:
            guard attempt > 0 else { return .seconds(1) }
            failures = UInt32(clamping: attempt)
        }
        #if os(iOS)
        return .milliseconds(retryDelayMs(failures: failures))
        #else
        // The macOS SwiftPM test host does not link the iOS framework.
        return failures >= 5 ? .seconds(30) : .seconds(1 << failures)
        #endif
    }
}

/// Chief's outbox (cmux-next-ios T23): a message sent while the link to the Mac drops or
/// reconnects waits ("Waiting for Studio…") and goes out again when the link is back, under its own
/// client id, so the Mac answers a copy it already has with that copy (its op ledger) and never posts
/// it twice. Not Delivered only for the Mac's refusal, or after it waited 10 minutes; Try Again
/// starts it over.
///
/// The rules are Rust's (cmux-mobile-link-ffi `send_outbox.rs`, `SendOutbox`); this class is glue:
/// it hands the store's sends and failures to the outbox, the link's ups and downs from
/// ``ChiefSession``, runs the resends it asks for and shows the rows it says. It lives as long as
/// its session, across the conversation store every new link makes.
///
/// Aziz, 2026-12-05, iPhone on 5G: "sometimes Chief messages I send on iOS end up not delivered,
/// then get sent a few seconds later or get sent on second attempt."
@MainActor
public final class ChiefSendOutbox: ConversationSendOutbox {
    /// The decisions, behind a seam the tests can see through (Rust on iOS; none elsewhere).
    let core: any ChiefSendOutboxCore
    /// The store whose rows show the outbox and that sends what it asks for.
    weak var store: ConversationStore?
    /// What a waiting row says.
    var waitingText: @MainActor () -> String
    /// Milliseconds of the outbox's clock (a monotonic one; tests move their own).
    let now: @MainActor () -> UInt64
    /// Wakes the outbox at its next deadline; nil in tests, which call ``tick()``.
    private let schedules: Bool
    private var wakeTask: Task<Void, Never>?
    private var wakeAt: UInt64?
    /// Whether resends can go out now (the last ``linkChanged(up:)``).
    private(set) var isUp = false
    /// Where unsent messages and their media are kept across a closed app (``UnsentStore``), and
    /// the Chief they are kept for (the session's target). Nil: memory only, as before.
    var disk: UnsentStore?
    var diskKey: String?

    init(core: any ChiefSendOutboxCore, waitingText: @escaping @MainActor () -> String,
         now: @escaping @MainActor () -> UInt64 = ChiefSendOutbox.monotonicMillis, schedules: Bool = true) {
        self.core = core
        self.waitingText = waitingText
        self.now = now
        self.schedules = schedules
    }

    /// The outbox of the Rust core, or nil where the core is not linked (macOS `swift test`).
    static func make(waitingText: @escaping @MainActor () -> String) -> ChiefSendOutbox? {
        #if canImport(CmuxMobileLinkFFI)
        return ChiefSendOutbox(core: RustSendOutboxCore(SendOutbox()), waitingText: waitingText)
        #else
        return nil
        #endif
    }

    nonisolated static func monotonicMillis() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds / 1_000_000
    }

    // MARK: ConversationSendOutbox

    public func willSend(clientID: String) {
        keepOnDisk(clientID)
        apply(core.sending(clientID: clientID, nowMs: now()), except: clientID)
    }

    public func sendFailed(clientID: String, error: any Error) -> ConversationDelivery {
        let failure = Self.failure(error)
        let plan = core.failed(clientID: clientID, failure: failure, nowMs: now())
        apply(plan, except: clientID)
        // A message the outbox let go (delivered meanwhile, deleted): the store leaves an
        // acknowledged row alone, and a refusal is still a refusal.
        guard let row = core.row(clientID: clientID) else { return .failed(failure.message) }
        let shown = delivery(row, reason: failure.message)
        if case let .failed(reason) = shown { disk?.setFailure(clientID, reason) }
        return shown
    }

    public func delivered(clientID: String) {
        core.delivered(clientID: clientID)
        disk?.remove(clientID)
    }

    public func dropped(clientID: String) {
        core.dropped(clientID: clientID)
        disk?.remove(clientID)
    }

    /// The outbox keeps every message it takes on disk until the Chief has it, in that Chief's
    /// room (``UnsentStore``): a message there is no room for is refused before it leaves its
    /// composer, so nothing that shows as waiting is ever let go for a newer one, and a closed
    /// app finds exactly what the screen showed.
    public func refusal(messages: Int, mediaBytes: Int) -> ConversationSendRefusal? {
        guard let disk, let diskKey, disk.activeAccount != nil else { return nil }
        switch disk.room(for: diskKey, mediaBytes: mediaBytes, messages: messages) {
        case .ok: return nil
        case .messagesFull: return .tooManyWaiting
        case .mediaFull: return .mediaRoomUsed
        case .tooLarge: return .attachmentsTooLarge
        }
    }

    // MARK: Kept on disk

    /// Why a kept message whose media is missing on disk is Not Delivered: its row says to add
    /// the attachment again (``ConversationDelivery/attachmentLostReason``).
    static let lostMediaReason = ConversationDelivery.attachmentLostReason

    /// Writes the message `clientID` and its media to disk, so it outlives the app.
    private func keepOnDisk(_ clientID: String) {
        guard let disk, let diskKey,
              let message = store?.messages.first(where: { $0.clientMessageID == clientID }),
              message.seq == nil, !message.isScheduled else { return }
        var bare = message
        var media: [(name: String, data: Data)] = []
        for index in bare.attachments.indices {
            if let data = bare.attachments[index].localData { media.append((bare.attachments[index].id, data)) }
            bare.attachments[index].localData = nil
        }
        guard let payload = try? JSONEncoder().encode(bare) else { return }
        disk.keep(id: clientID, key: diskKey, payload: payload, at: message.sentAt, media: media)
    }

    /// The messages kept on disk for this Chief that `store` does not show (a relaunch, or this
    /// Chief shown again): they show as they were left. One that was waiting goes out again when
    /// the link is up, under its own client id, so the Mac answers a copy it has with that copy.
    /// One the Mac refused, or that waited too long, stays Not Delivered with Try Again. One whose
    /// media is missing on disk keeps its text and says to add the attachment again.
    func restore(into store: ConversationStore) {
        guard let disk, let diskKey else { return }
        let shown = Set(store.messages.compactMap(\.clientMessageID))
        var rows: [ConversationMessage] = []
        var waiting: [String] = []
        for entry in disk.entries(for: diskKey) where !shown.contains(entry.id) {
            guard var message = try? JSONDecoder().decode(ConversationMessage.self, from: entry.payload) else {
                disk.remove(entry.id)
                continue
            }
            let blobs = Dictionary(entry.blobs.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
            var lost = entry.lostMedia
            message.attachments = message.attachments.compactMap { attachment in
                guard let data = blobs[attachment.id].flatMap(disk.data(of:)) else {
                    lost = true
                    return nil
                }
                var attachment = attachment
                attachment.localData = data
                return attachment
            }
            if lost, message.text.isEmpty, message.attachments.isEmpty {
                // Nothing of it is left to send or to show.
                disk.remove(entry.id)
                continue
            }
            if lost {
                message.delivery = .failed(Self.lostMediaReason)
                disk.setFailure(entry.id, Self.lostMediaReason)
            } else if let failure = entry.failure {
                message.delivery = .failed(failure)
            } else {
                message.delivery = .waiting(waitingText())
                waiting.append(entry.id)
            }
            rows.append(message)
        }
        guard !rows.isEmpty else { return }
        store.adoptUnsent(rows, waiting: waitingText())
        // The outbox holds each waiting one as a send that met a link going down: it goes again
        // with the others when the link is up, and its 10 minutes start now.
        let offline = ChiefSendFailure(domain: "link", code: "restored", message: "kept from the last run")
        var wake: UInt64?
        for id in waiting where core.row(clientID: id) == nil {
            _ = core.sending(clientID: id, nowMs: now())
            wake = core.failed(clientID: id, failure: offline, nowMs: now()).wakeAtMs
        }
        if !waiting.isEmpty { schedule(wake) }
    }

    /// Unsent rows leaving with a store for another Chief. Those kept on disk stay there for
    /// their own Chief and show again with it; the rest are returned (their text goes back to
    /// the composer, as before).
    func release(_ rows: [ConversationMessage]) -> [ConversationMessage] {
        guard let disk else { return rows }
        var loose: [ConversationMessage] = []
        for row in rows {
            if let id = row.clientMessageID, disk.entry(id) != nil {
                core.dropped(clientID: id)
            } else {
                loose.append(row)
            }
        }
        return loose
    }

    // MARK: From the session

    /// The conversation can take resends now (`up`: connected over a route that reaches the Mac's
    /// own conversation), or lost that. Up sends every waiting message again, oldest first.
    func linkChanged(up: Bool) {
        isUp = up
        apply(core.connected(up: up, nowMs: now()))
    }

    /// Time passed: a wait that ran out is Not Delivered; a lost answer's backoff that ran out sends again.
    func tick() {
        apply(core.tick(nowMs: now()))
    }

    /// Unsent rows of the store being replaced, for the store that replaces it (the same Chief on a
    /// new link): they keep their client ids, so the outbox sends them from there.
    func carry(_ rows: [ConversationMessage], to store: ConversationStore) {
        let pending = Set(core.pending())
        // A row the outbox does not hold (never handed to it) has nothing to send it again: Not
        // Delivered, with Try Again, rather than waiting for good.
        let rows = rows.map { row in
            var row = row
            if row.delivery?.isFailed != true, !(row.clientMessageID.map(pending.contains) ?? false) {
                row.delivery = .failed(Self.notHeldReason)
            }
            return row
        }
        store.adoptUnsent(rows, waiting: waitingText())
    }

    /// Why a carried message the outbox never held is Not Delivered (diagnostics).
    static let notHeldReason = "the outbox never held this message"

    /// Unsent rows that leave with a store for another Chief: never sent again from here.
    func forget(_ rows: [ConversationMessage]) {
        for row in rows { if let id = row.clientMessageID { core.dropped(clientID: id) } }
    }

    /// The messages waiting or in flight, oldest first (diagnostics, tests).
    var pending: [String] { core.pending() }

    // MARK: Applying a plan

    /// Runs the resends `plan` asks for, then shows its other changes (a resend sets its row itself).
    /// `except`: the row the store is setting itself (the send or failure being reported).
    private func apply(_ plan: ChiefOutboxPlan, except: String? = nil) {
        if let store {
            for id in plan.send where !store.resend(clientID: id) {
                // No such row any more (the store has it acknowledged, or it was deleted).
                core.delivered(clientID: id)
            }
            for change in plan.changes where change.clientID != except && !plan.send.contains(change.clientID) {
                let shown = delivery(change.row, reason: nil)
                if case let .failed(reason) = shown { disk?.setFailure(change.clientID, reason) }
                store.setUnsentDelivery(clientID: change.clientID, shown)
            }
        }
        schedule(plan.wakeAtMs)
    }

    private func delivery(_ row: ChiefOutboxRow, reason: String?) -> ConversationDelivery {
        switch row {
        case .sending: .sending
        case .waiting: .waiting(waitingText())
        case .refused(let message): .failed(message)
        case .timedOut: .failed(reason ?? Self.timedOutReason)
        }
    }

    /// Why a message that waited too long is Not Delivered (diagnostics; the row says Not Delivered).
    static let timedOutReason = "the Mac did not take it within 10 minutes"

    private func schedule(_ at: UInt64?) {
        guard schedules, at != wakeAt else { return }
        wakeTask?.cancel()
        wakeAt = at
        guard let at else { return }
        let delay = at > now() ? at - now() : 0
        // task-owner: this outbox; replaced by the next deadline, ends with it
        wakeTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.wakeAt = nil
            self.tick()
        }
    }

    /// The failure as the outbox reads it: where it came from, its code and its words.
    static func failure(_ error: any Error) -> ChiefSendFailure {
        switch error {
        case let error as LinkError:
            ChiefSendFailure(domain: "link", code: error.code, message: error.message)
        case let error as ConversationBackendError:
            ChiefSendFailure(domain: "backend", code: String(error.code), message: error.message)
        case let error as URLError:
            ChiefSendFailure(domain: "network", code: String(error.errorCode), message: error.localizedDescription)
        case is CancellationError:
            ChiefSendFailure(domain: "cancelled", code: "", message: "cancelled")
        default:
            ChiefSendFailure(domain: "other", code: String(describing: type(of: error)), message: String(describing: error))
        }
    }
}

/// One failed attempt, as ``ChiefSendOutbox/failure(_:)`` reads it.
struct ChiefSendFailure: Equatable, Sendable {
    var domain: String
    var code: String
    var message: String
}

/// What an outbox row shows (the Rust `OutboxRow`).
enum ChiefOutboxRow: Equatable, Sendable {
    case sending
    case waiting
    case refused(String)
    case timedOut
}

/// What to do after an event (the Rust `OutboxPlan`).
struct ChiefOutboxPlan: Equatable, Sendable {
    struct Change: Equatable, Sendable {
        var clientID: String
        var row: ChiefOutboxRow
    }

    var send: [String] = []
    var changes: [Change] = []
    var wakeAtMs: UInt64?
}

/// The outbox's decisions (``ChiefSendOutbox``): the Rust `SendOutbox` on iOS.
@MainActor
protocol ChiefSendOutboxCore: AnyObject {
    func sending(clientID: String, nowMs: UInt64) -> ChiefOutboxPlan
    func failed(clientID: String, failure: ChiefSendFailure, nowMs: UInt64) -> ChiefOutboxPlan
    func delivered(clientID: String)
    func dropped(clientID: String)
    func connected(up: Bool, nowMs: UInt64) -> ChiefOutboxPlan
    func tick(nowMs: UInt64) -> ChiefOutboxPlan
    func row(clientID: String) -> ChiefOutboxRow?
    func pending() -> [String]
}

#if canImport(CmuxMobileLinkFFI)
/// The Rust outbox (cmux-mobile-link-ffi `send_outbox.rs`) as ``ChiefSendOutboxCore``.
@MainActor
final class RustSendOutboxCore: ChiefSendOutboxCore {
    let outbox: SendOutbox

    init(_ outbox: SendOutbox) {
        self.outbox = outbox
    }

    func sending(clientID: String, nowMs: UInt64) -> ChiefOutboxPlan {
        Self.plan(outbox.sending(clientId: clientID, nowMs: nowMs))
    }

    func failed(clientID: String, failure: ChiefSendFailure, nowMs: UInt64) -> ChiefOutboxPlan {
        let failure = SendFailure(domain: failure.domain, code: failure.code, message: failure.message)
        return Self.plan(outbox.failed(clientId: clientID, failure: failure, nowMs: nowMs))
    }

    func delivered(clientID: String) { outbox.delivered(clientId: clientID) }
    func dropped(clientID: String) { outbox.dropped(clientId: clientID) }

    func connected(up: Bool, nowMs: UInt64) -> ChiefOutboxPlan {
        Self.plan(outbox.connected(up: up, nowMs: nowMs))
    }

    func tick(nowMs: UInt64) -> ChiefOutboxPlan {
        Self.plan(outbox.tick(nowMs: nowMs))
    }

    func row(clientID: String) -> ChiefOutboxRow? {
        outbox.row(clientId: clientID).map(Self.row)
    }

    func pending() -> [String] { outbox.pending() }

    private static func plan(_ plan: OutboxPlan) -> ChiefOutboxPlan {
        ChiefOutboxPlan(send: plan.send,
                        changes: plan.changes.map { .init(clientID: $0.clientId, row: row($0.row)) },
                        wakeAtMs: plan.wakeAtMs)
    }

    private static func row(_ row: OutboxRow) -> ChiefOutboxRow {
        switch row {
        case .sending: .sending
        case .waiting: .waiting
        case .refused(let message): .refused(message)
        case .timedOut: .timedOut
        }
    }
}
#endif
