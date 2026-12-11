import CmuxNextWakeups
import Foundation
import os
public import CmuxNextDesignTokens

/// The one quit hook for unsaved state (R96). The registry holds every
/// participant weakly; `save` runs every save concurrently, each bounded by
/// its own deadline on the injected clock (a timeout ends the wait, not a
/// write already in progress); a saved or discarded participant's recovery
/// draft goes away, a failed one keeps it.
@MainActor
public final class QuitUnsavedRegistry {
    /// The longest deadline a participant may declare.
    public static let maxDeadline: Duration = .seconds(30)

    private struct Entry {
        let token: Int
        weak var participant: (any QuitUnsavedParticipant)?
    }

    private let clock: any Clock<Duration>
    private let drafts: RecoveryDraftStore?
    private var entries: [Entry] = []
    private var nextToken = 1

    public init(clock: any Clock<Duration> = ContinuousClock(), drafts: RecoveryDraftStore? = nil) {
        self.clock = clock
        self.drafts = drafts
    }

    /// Registers `participant` weakly. An id that is not
    /// `file:<host id>:<absolute path>` (see `QuitParticipantID`) is refused:
    /// it is logged by its shape only and the returned registration is
    /// inactive (`isActive` false).
    @discardableResult
    public func register(_ participant: any QuitUnsavedParticipant) -> QuitUnsavedRegistration {
        let id = participant.quitParticipantID
        guard QuitParticipantID.isValid(id) else {
            Logger(subsystem: "com.cmuxterm.app.next", category: "app.quit")
                .error("refused quit participant id (\(QuitParticipantID.shape(id), privacy: .public))")
            return QuitUnsavedRegistration(onCancel: nil)
        }
        let token = nextToken
        nextToken += 1
        entries.append(Entry(token: token, participant: participant))
        return QuitUnsavedRegistration { [weak self] in self?.entries.removeAll { $0.token == token } }
    }

    /// Participants with unsaved changes, one per id, in registration order.
    public func unsaved() -> [any QuitUnsavedParticipant] {
        entries.removeAll { $0.participant == nil }
        let live = entries.compactMap(\.participant)
        let weighed = live.map { Weighed(id: $0.quitParticipantID, hasUnsavedChanges: $0.hasUnsavedChanges) }
        // cmux-design-core's `overlay.quitUnsaved` picks the ids, in registration order.
        let ids = DesignCore.value("overlay.quitUnsaved", UnsavedRequest(participants: weighed),
                                   as: [String].self, else: weighed.filter(\.hasUnsavedChanges).map(\.id))
        var byID: [String: any QuitUnsavedParticipant] = [:]
        for (participant, facts) in zip(live, weighed) where facts.hasUnsavedChanges && byID[facts.id] == nil {
            byID[facts.id] = participant
        }
        return ids.compactMap { byID[$0] }
    }

    private nonisolated struct Weighed: Encodable {
        let id: String
        let hasUnsavedChanges: Bool
    }

    private nonisolated struct UnsavedRequest: Encodable {
        let participants: [Weighed]
    }

    private nonisolated struct DeadlineRequest: Encodable {
        let participant: Double
        let cap: Double?
    }

    /// `overlay.quitDeadline`: the participant's deadline under `cap` and ``maxDeadline``. The
    /// answer picks one of those durations back, so the timer waits exactly as long as before.
    static func flushDeadline(_ participant: Duration, cap: Duration?) -> Duration {
        let candidates = [participant, cap ?? maxDeadline, maxDeadline]
        let seconds = DesignCore.value("overlay.quitDeadline",
                                       DeadlineRequest(participant: participant.quitSeconds, cap: cap?.quitSeconds),
                                       as: Double.self, else: participant.quitSeconds)
        return candidates.first { $0.quitSeconds == seconds } ?? min(participant, cap ?? maxDeadline, maxDeadline)
    }

    /// Saves `participants` concurrently. `deadlineCap` lowers every
    /// deadline (non-interactive quits use 3 s). `saving` reports the titles
    /// still saving after each change.
    public func save(_ participants: [any QuitUnsavedParticipant], deadlineCap: Duration? = nil,
                     saving: (([String]) -> Void)? = nil) async -> [QuitFlushOutcome] {
        var pending = participants.map(\.quitTitle)
        saving?(pending)
        // Every save starts now (each in its own main-actor task with its
        // own deadline); the results are then collected in order.
        let saves = participants.map { participant in
            let deadline = Self.flushDeadline(participant.quitFlushDeadline, cap: deadlineCap)
            return Task { @MainActor in await self.saveOne(participant, within: deadline) }
        }
        var outcomes: [QuitFlushOutcome] = []
        for save in saves {
            let outcome = await save.value
            outcomes.append(outcome)
            if let index = pending.firstIndex(of: outcome.title) { pending.remove(at: index) }
            saving?(pending)
        }
        for outcome in outcomes where outcome.result == .saved { await drafts?.remove(id: outcome.id) }
        return outcomes
    }

    /// "Don't Save": discards each and removes its draft.
    public func discard(_ participants: [any QuitUnsavedParticipant]) async {
        for participant in participants {
            await participant.discardForQuit()
            await drafts?.remove(id: participant.quitParticipantID)
        }
    }

    /// One save raced against its deadline. The write runs in its own task,
    /// so a timeout never cancels a write in progress.
    private func saveOne(_ participant: any QuitUnsavedParticipant, within deadline: Duration) async -> QuitFlushOutcome {
        let id = participant.quitParticipantID
        let title = participant.quitTitle
        let timer = DemandTimer(owner: "quit-flush", clock: clock)
        let result: QuitFlushOutcome.Result = await withCheckedContinuation { continuation in
            let once = QuitFlushOnce(continuation)
            timer.schedule(after: deadline) { @MainActor in once.resume(.timedOut) }
            Task { @MainActor in
                do {
                    try await participant.flushForQuit()
                    once.resume(.saved)
                } catch let error as QuitFlushError {
                    once.resume(.failed(error.reason))
                } catch {
                    once.resume(.failed(error.localizedDescription))
                }
            }
        }
        timer.cancel()
        return QuitFlushOutcome(id: id, title: title, result: result)
    }
}

private extension Duration {
    var quitSeconds: Double {
        let (whole, atto) = components
        return Double(whole) + Double(atto) * 1e-18
    }
}

/// Ends a registration; the registry also drops a participant that deallocates.
@MainActor
public final class QuitUnsavedRegistration {
    private var onCancel: (() -> Void)?
    /// False after `cancel`, and for a participant the registry refused.
    public var isActive: Bool { onCancel != nil }

    init(onCancel: (() -> Void)?) {
        self.onCancel = onCancel
    }

    public func cancel() {
        onCancel?()
        onCancel = nil
    }
}

/// Resumes a save's continuation once (the save or its deadline, first).
@MainActor
final class QuitFlushOnce {
    private var continuation: CheckedContinuation<QuitFlushOutcome.Result, Never>?

    init(_ continuation: CheckedContinuation<QuitFlushOutcome.Result, Never>) {
        self.continuation = continuation
    }

    func resume(_ result: QuitFlushOutcome.Result) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}
