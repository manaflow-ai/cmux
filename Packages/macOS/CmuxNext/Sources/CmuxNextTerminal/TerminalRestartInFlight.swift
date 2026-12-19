extension TerminalSession {
    /// The app restarts this terminal's tab and that restart is in flight (a kept tab that waits its turn,
    /// a parked tab at its first show); the app's terminal link watch sets it. Until the restart lands or
    /// fails, an attach the session refuses reads "Restoring…" over the saved screen, never
    /// "Disconnected: could not attach": the app knows the terminal is on its way. A restart that failed
    /// says so, with its button, as before.
    public var restartInFlight: Bool {
        get { view.restartInFlight }
        set { view.restartInFlight = newValue }
    }
}

extension TerminalHostView {
    /// Whether the app restarts this terminal's tab (``TerminalSession/restartInFlight``): the status
    /// label reads a refused attach as restoring meanwhile (``TerminalStatusLabel/restartInFlight``).
    var restartInFlight: Bool {
        get { statusLabel.restartInFlight }
        set { statusLabel.restartInFlight = newValue }
    }
}
