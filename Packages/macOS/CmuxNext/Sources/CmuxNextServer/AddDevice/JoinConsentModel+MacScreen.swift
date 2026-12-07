extension JoinConsentModel {
    /// Mac Screen's gate (``MacScreenHubHost/consentGate``): a fresh read, then what it allows.
    package func macScreenGate(control: Bool, requester: String) async -> Bool {
        guard enabled else { return true }
        // SECURITY: a capture fixture (debug.join_consent) never authorizes a live session.
        // Checked again after the read: a fixture set while it ran never authorizes either.
        if fixtureActive() { return false }
        let allowed = await allowsMacScreen(control: control, requester: requester)
        return allowed && !fixtureActive()
    }

    /// What the last read allows a running Mac Screen session of `scope`.
    package func macScreenPermits(control: Bool) -> Bool {
        guard enabled else { return true }
        return !fixtureActive() && permitsMacScreen(control: control)
    }
}
