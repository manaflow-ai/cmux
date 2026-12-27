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
    public func follow(settings: SettingsController) {
        Self.invalidateGrants(grantGate, onEveryLoadOf: settings)
        // task-owner: the model's `following`, cancelled with it; one read per Labs change or folder burst
        following = Task { [weak self, weak settings] in
            // task-owner: the folder's watch; cancelled with `following`
            let watch = Task { [weak self] in
                guard let folder = MachineConsentChanges.folder else { return }
                await Self.followAsks({ [weak self] in self }, MachineConsentChanges(folder: folder).events())
            }
            var reading: Task<Void, Never>?
            defer {
                watch.cancel()
                reading?.cancel()
            }
            var last: Bool?
            guard let settings else { return }
            for await on in ObservationStream({ settings.snapshot.machineJoin }) {
                guard let self, !Task.isCancelled else { return }
                if let last, last != on {
                    featureSwitched()
                    reading?.cancel()
                    reading = Task { [weak self] in await self?.refresh() }
                }
                last = on
            }
        }
    }

    /// How often a failed join status is read again for an ask that waits for it.
    static let statusRetries = 4
    /// Reads after each change in acpmux's folder.
    static func followAsks(_ model: @MainActor () -> JoinConsentModel?, _ changes: AsyncStream<Void>, spacing: Duration = .seconds(5),
                           retry: Backoff = Backoff(initial: .seconds(1), maximum: .seconds(8))) async {
        for await _ in changes {
            guard let model = model(), !Task.isCancelled else { return }
            await model.refresh()
        }
    }

    /// The app's account changed.
    func accountSwitched() async { await refresh() }

    /// SECURITY: every settings load (the Labs switch moves only through one) invalidates the grant gate as
    /// it happens, in the load itself (``SettingsController/onEveryLoad(_:)``, on the main actor, before the
    /// load changes anything), never behind a task: a grant the line checks on its own queue right after a
    /// load is already stale. Every load, so a second load right after is caught too. Ends with the settings.
    public static func invalidateGrants(_ gate: JoinConsentGrantGate, onEveryLoadOf settings: SettingsController) {
        settings.onEveryLoad { gate.invalidate() }
    }
}
