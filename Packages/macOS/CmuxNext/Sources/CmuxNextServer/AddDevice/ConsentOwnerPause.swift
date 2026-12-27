/// The wait after a cancelled Touch ID or password question of a consent card (``JoinConsentAskPanel``,
/// ``ReadGrantAskPanel``). Any press may start that question, so a program could put it up again without end until
/// the person gives in: each cancelled one doubles the wait, and an answer ends it. The person's own click on Allow
/// does not wait.
struct ConsentOwnerPause {
    static let first: Duration = .seconds(10)
    static let longest: Duration = .seconds(300)

    /// The time now (tests move it by hand).
    private let now: @MainActor () -> ContinuousClock.Instant
    private var until: ContinuousClock.Instant?
    private var next = Self.first

    init(now: @escaping @MainActor () -> ContinuousClock.Instant = { ContinuousClock.now }) {
        self.now = now
    }

    @MainActor var waits: Bool { until.map { now() < $0 } ?? false }

    /// The question ended: `cancelled`, or with any other answer.
    @MainActor mutating func ended(cancelled: Bool) {
        until = cancelled ? now() + next : nil
        next = cancelled ? min(next * 2, Self.longest) : Self.first
    }
}

extension JoinConsentModel {
    /// The sheet's other way (``CmuxDialogButton/ownerWay(after:)``), which any press may start: Allow after the
    /// device owner's own check, not again at once after a cancelled one.
    func answerByOwner() async {
        guard ask != nil, !writing else { return }
        guard !ownerPause.waits else { return allowRefused(why: "a question soon after a cancelled one", saying: JoinConsentStrings.confirmWaits) }
        ownerPause.ended(cancelled: await answer(allow: true) == JoinConsentStrings.confirmCancelled)
    }
}

extension ReadGrantAskModel {
    /// The card's other way, which any press may start (``JoinConsentModel/answerByOwner()``).
    func answerByOwner() async {
        guard ask != nil, !writing else { return }
        guard !ownerPause.waits else { return allowRefused(why: "a question soon after a cancelled one", saying: JoinConsentStrings.confirmWaits) }
        ownerPause.ended(cancelled: await answer(allow: true) == ReadGrantAskStrings.confirmCancelled)
    }
}
