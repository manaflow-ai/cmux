import CmuxNextMobile
import Foundation

/// Starting cmux from a phone (`mobile.startFromPhone`, cmux-next-ios PROTOCOL.md and SECURITY.md
/// "Starting cmux from a phone") and the phone-link keep-awake (`phone.keepAwakeWhileConnected`).
extension IPhoneHostService {
    /// Follows `mobile.startFromPhone`: every writer (the Settings page, `cmux settings`, cmux.json) reaches it.
    func followStartFromPhone(_ read: @escaping @MainActor @Sendable () -> Bool) {
        followingStartFromPhone?.cancel()
        // task-owner: lives as long as the app (stop() cancels it); one apply per settings change
        followingStartFromPhone = Task { [weak self] in
            for await on in ObservationStream(read) {
                guard let self else { return }
                startFromPhone = on
                applyStandby()
            }
        }
    }

    /// The setting applies only with iPhone connections on for a signed-in account this Mac was not removed
    /// from. On: the login item is registered and hostd makes the standby key and `standby.json`. Off: the login
    /// item goes (the helper stops at once) and the files with it. A quit changes nothing here: the helper is
    /// what keeps the Mac listed after it.
    func applyStandby() {
        guard let dependencies, dependencies.standbyDirectory != nil || dependencies.standbyAgent != nil else { return }
        // Until the setting and the account are read, nothing changes: a launch must not drop the login item the
        // helper runs from while the session restores.
        guard allowedRead, standbyAccountSeen || !startFromPhone else { return }
        let applies = startFromPhone && allowed && account != nil && !removed
        guard applies != standbyApplies else { return }
        standbyApplies = applies
        if let agent = dependencies.standbyAgent { standbyAgentStatus = agent.apply(applies) }
        let supervisor = supervisor
        let directory = dependencies.standbyDirectory
        // task-owner: one actor hop per change; the supervisor replays the newest to each hostd
        Task { await supervisor.setStandby(enabled: applies, directory: directory) }
    }

    /// hostd's first phone linked, or its last one went: a link counts for two more minutes after it ends.
    func phoneLinksChanged(linked: Bool) {
        phoneLinkGrace?.cancel()
        phoneLinkGrace = nil
        if linked {
            phoneLinkedNow = true
            setPhoneLinked(true)
            return
        }
        guard phoneLinkedNow else { return }
        let clock = phoneLinkClock
        // task-owner: one two-minute grace per last link; a new link or stop() cancels it
        phoneLinkGrace = Task { [weak self] in
            do { try await clock.sleep(for: .seconds(120)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            phoneLinkedNow = false
            setPhoneLinked(false)
        }
    }
}

#if DEBUG
extension IPhoneHostService {
    /// Folds one hostd event into the page's state as the supervisor's stream would (tests only).
    func applyForTests(_ event: MobileHostEvent) {
        state.apply(event, at: Date())
    }
}
#endif
