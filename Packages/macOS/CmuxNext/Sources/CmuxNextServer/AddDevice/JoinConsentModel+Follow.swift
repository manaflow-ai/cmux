public import CmuxNextSettings
import CmuxNextCompat
import CmuxNextWakeups

extension JoinConsentModel {
    /// Follows the Labs switch (a change drops what was read at once and reads again; turning it on stops
    /// a Mac Screen session until a read allows it) and acpmux's machine consent folder
    /// (``MachineConsentChanges``), where a join, a consent change or a refusal lands: one read at the start, then
    /// each burst of changes there is one `machine_consent_get`, never a read of the files. Event-driven, never a poll.
    /// The folder is followed with the Labs switch off too, and with cmux behind other apps: another Mac's ask shows
    /// its sheet as it comes. A change is taken at once, never behind a read still running. Everything ends with the
    /// model (``JoinConsentModel/following``).
    ///
    /// `account` is cmux's signed-in account: another one closes an open ask (``accountSwitched()``). Nil to an account
    /// is the sign-in restored at launch, which changes nothing.
    public func follow(settings: SettingsController, account: @escaping @MainActor () -> String? = { nil }) {
        Self.invalidateGrants(grantGate, onEveryLoadOf: settings)
        // task-owner: the model's `following`, cancelled with it; one read per Labs change or folder burst
        following = Task { [weak self, weak settings] in
            var watch = self?.watchFolder()
            // task-owner: cancelled with `following`; one read per account change
            let accounts = Task { [weak self] in
                var last: String?
                for await now in ObservationStream(account) {
                    guard !Task.isCancelled else { return }
                    if last != nil, last != now { await self?.accountSwitched() }
                    last = now
                }
            }
            var reading: Task<Void, Never>?
            defer {
                watch?.cancel()
                accounts.cancel()
                reading?.cancel()
            }
            var last: Bool?
            guard let settings else { return }
            for await on in ObservationStream({ settings.snapshot.machineJoin }) {
                guard let self, !Task.isCancelled else { return }
                if let last, last != on {
                    featureSwitched()
                    watch?.cancel()
                    watch = watchFolder()
                    reading?.cancel()
                    reading = Task { [weak self] in await self?.refresh() }
                }
                last = on
            }
        }
    }

    /// The folder's watch (``follow(settings:account:)``). A Labs change starts it again, so with the switch on no change
    /// waits for the spacing of a read with it off.
    private func watchFolder() -> Task<Void, Never> {
        // task-owner: cancelled with `following`
        Task { [weak self] in
            guard let folder = MachineConsentChanges.folder else { return }
            await Self.followAsks({ [weak self] in self }, MachineConsentChanges(folder: folder).events())
        }
    }

    /// How often a failed join status is read again for an ask that waits for it.
    static let statusRetries = 4

    /// Reads after each change in acpmux's folder (`changes` holds the newest one). With the Labs switch off nothing
    /// serves on a read, so the next waits `spacing`: each read starts a process that asks the hub. An ask whose join
    /// status could not be read is read again a few times, spaced by `retry`; a new change takes over from that.
    static func followAsks(_ model: @MainActor () -> JoinConsentModel?, _ changes: AsyncStream<Void>, spacing: Duration = .seconds(5),
                           retry: Backoff = Backoff(initial: .seconds(1), maximum: .seconds(8))) async {
        var again: Task<Void, Never>?
        defer { again?.cancel() }
        for await _ in changes {
            again?.cancel()
            guard let read = model(), !Task.isCancelled else { return }
            await read.refresh()
            if read.askWaitsForStatus {
                // task-owner: at most `statusRetries` reads; cancelled by the next change and with this watch
                again = Task { [weak read] in
                    var backoff = retry
                    for _ in 0..<statusRetries {
                        guard (try? await backoff.wait(owner: "JoinConsentModel.status")) != nil, let read, read.askWaitsForStatus else { return }
                        await read.refresh()
                    }
                }
            }
            guard !read.enabled else { continue }
            var gap = Backoff(initial: spacing, maximum: spacing, multiplier: 1, jitter: 0)
            try? await gap.wait(owner: "JoinConsentModel.changes")
        }
    }

    /// Another Mac asks and the sheet has not shown it, because this Mac's join status could not be read.
    private var askWaitsForStatus: Bool {
        guard ask == nil, status == nil, let consent else { return false }
        return consent.signedInMachinesAskOpen && consent.lastRefusalAt != shownSignedInAsk
    }

    /// SECURITY: cmux's account changed: a grant on its way is never sent, another Mac's ask of the old account
    /// closes with no answer, and what acpmux holds is read again.
    func accountSwitched() async {
        grantGate.invalidate()
        generation += 1
        if ask?.surface == .signedInMachines { dismissAsk() }
        await refresh()
    }

    /// The sheet goes away with no answer written; the same ask shows again after a while (``cameForward(at:)``).
    /// Also while a Not now is being kept, which goes on and counts; never over a grant still landing.
    func putAway(at now: ContinuousClock.Instant = .now) {
        guard !writing || declining, let ask else { return }
        away = PutAway(at: now, account: ask.account ?? consent?.account)
        dismissAsk()
    }

    /// An ask put away with no answer: when, and the account it was for (nil when none was known).
    struct PutAway {
        var at: ContinuousClock.Instant
        var account: String?
    }

    /// SECURITY: an ask was put away and its time is not over: no ask for that account shows, whatever the other
    /// machine sends (each new request gives acpmux's refusal a new time). An unknown account counts as the same one.
    func staysAway(for refusal: JoinConsentRefusal, at now: ContinuousClock.Instant = .now) -> Bool {
        guard let away, now - away.at < Self.putAwayFor else { return false }
        guard let was = away.account, let account = refusal.account ?? consent?.account else { return true }
        return was == account
    }

    /// How long an ask put away with no answer stays away.
    static let putAwayFor: Duration = .seconds(10 * 60)

    /// cmux came to the front: acpmux is read again, and another Mac's ask put away long enough ago shows again (any
    /// program may have put it away). One the person answered does not.
    public func cameForward(at now: ContinuousClock.Instant = .now) async {
        if let away, now - away.at >= Self.putAwayFor {
            self.away = nil
            shownSignedInAsk = nil
        }
        await refresh()
    }

    /// SECURITY: every settings load (the Labs switch moves only through one) invalidates the grant gate as
    /// it happens, in the load itself (``SettingsController/onEveryLoad(_:)``, on the main actor, before the
    /// load changes anything), never behind a task: a grant the line checks on its own queue right after a
    /// load is already stale. Every load, so a second load right after is caught too. Ends with the settings.
    public static func invalidateGrants(_ gate: JoinConsentGrantGate, onEveryLoadOf settings: SettingsController) {
        settings.onEveryLoad { gate.invalidate() }
    }
}
