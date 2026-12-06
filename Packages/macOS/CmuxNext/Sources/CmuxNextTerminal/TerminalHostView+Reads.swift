import AppKit

/// What the host's chrome shows, for diagnostics and tests, and the no-free-PTY notice's state.
extension TerminalHostView {
    /// How many terminals cmux has open on this Mac, set by the App before the host loss of a terminal of this Mac
    /// (nil: another machine's), so the notice can say how much of the full PTY table is cmux's.
    public var noFreePtyCmuxTerminals: Int? {
        get { noFreePty.cmuxTerminals }
        set { if noFreePty.setCmuxTerminals(newValue), syncNoFreePtyNotice() { needsLayout = true } }
    }

    /// Whether the shell ended without starting because the machine had no free PTY: the terminal's area says so
    /// (``TerminalNoFreePtyNotice``) in place of the status label and the restart button, and starts it again by itself.
    var showsNoFreePty: Bool { shownStatus == .exited && hostLoss == .restartFailedNoFreeTerminal }

    /// The status label for the current state; none while the no-free-PTY notice says it.
    func showStatusLabel() -> Bool {
        if showsNoFreePty { return statusLabel.show(.connected, hostLoss: nil, cause: nil, stall: nil) }
        return statusLabel.show(shownStatus, hostLoss: hostLoss, cause: hostLossCause, stall: shellStall)
    }

    func syncNoFreePtyNotice() -> Bool {
        noFreePty.sync(showing: showsNoFreePty, status: shownStatus, restart: onRestart) { addChrome($0, .overlay) }
    }

    /// The restart button's title while shown ("Restart Shell Here" or
    /// "Recover"), nil while hidden (diagnostics and tests).
    var restartButtonTitle: String? {
        guard let restartButton, !restartButton.isHidden else { return nil }
        return restartButton.shownTitle
    }

    /// The no-free-PTY notice's words while shown, nil while hidden (diagnostics and tests).
    var noFreePtyText: String? { noFreePty.shownText }
}
