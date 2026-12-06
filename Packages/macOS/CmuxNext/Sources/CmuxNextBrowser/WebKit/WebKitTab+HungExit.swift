import Foundation

/// Reload, Hard Reload, Back, Forward and a typed address on a hung page end its web content process first and run in
/// the new one (``BrowserHungExit``, CMUX-2254), as on Chromium (`CEFTab+HungExit`). Sent to the hung process they
/// waited behind its hang.
extension WebKitTab {
    /// On a hung page, ends its process as the card's Exit page does and keeps `action` for the end
    /// (`webContentProcessEnded` runs it); true then, and the caller stops. False on a page that answers, or with no
    /// process to end: the caller goes on.
    func endsHungPageFirst(_ action: @escaping @MainActor () -> Void) -> Bool {
        // A suspended page is not ended here: hibernation replaces it when its process ends, and the action would be lost.
        guard !isClosed, state.isUnresponsive, state.processExit == nil, !webView.cmuxIsSuspended else { return false }
        // The end is already asked for (Exit page, an earlier way out): the action waits for it; a later way out
        // replaces an earlier one.
        if hungExit.endAsked || endedByPerson { hungExit.keep(action); return true }
        guard case .pids(let pids) = contentProcesses, !pids.isEmpty else { return false }
        hangRecheck.cancel()
        hungExit.keep(action)
        // The person's end: no automatic reload follows it, their action does.
        endedByPerson = true
        for pid in pids { kill(pid, SIGKILL) }
        return true
    }

    /// After the process ended: the person's way out of the hung page runs in a new process, once WebKit's process-end
    /// callback returned (a reload asked inside it started no navigation: the sad tab stayed); without one, the reload a
    /// memory end owes runs when the page is on screen.
    func runHungExitElseReload(owed: Bool) {
        if let action = hungExit.take() {
            Task { action() }
        } else if owed, webView.window?.isVisible == true, !webView.isHiddenOrHasHiddenAncestor {
            reloadOwedAfterExit()
        }
    }
}
