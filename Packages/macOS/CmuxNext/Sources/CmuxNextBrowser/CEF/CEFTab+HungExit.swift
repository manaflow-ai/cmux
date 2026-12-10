import Foundation

/// Reload, Hard Reload, Back, Forward and a typed address on a hung page end its renderer first and run on the new
/// one (``BrowserHungExit``, CMUX-2254). Sent to the hung renderer they waited behind its hang: the card went away
/// and the page stayed frozen.
extension CEFTab {
    /// On a hung page, ends its renderer as the card's Exit page does and keeps `action` for the end
    /// (`rendererTerminated` runs it); true then, and the caller stops. False on a page that answers: the caller goes on.
    func endsHungPageFirst(_ action: @escaping @MainActor () -> Void) -> Bool {
        guard !isClosed, state.isUnresponsive, state.processExit == nil, let browserID else { return false }
        // The end is already asked for (Exit page, the hidden-hang bound, an earlier way out): Chromium holds no hang
        // callback any more, so the action waits for that end; a later way out replaces an earlier one.
        if hungExit.endAsked || rendererEndedForHang { hungExit.keep(action); return true }
        // 0: Chromium holds no hang callback (the page answered meanwhile), so nothing ends: the action goes to the page.
        guard runtime.shim?.unresponsiveReply(browserID, 1) == 1 else { return false }
        hungExit.keep(action)
        runtime.logger.error("page unresponsive tab=\(self.id.rawValue, privacy: .public): ending its renderer for the person's navigation")
        hiddenHangBound.cancel()
        return true
    }

    /// The renderer ended. With a way out waiting, the end was the person's: no automatic reload is owed and the way
    /// out runs (``runHungExit()``), as WebKit's `endedByPerson`.
    ///
    /// - Returns: True when a way out waits.
    func endedForHungExit() -> Bool {
        guard hungExit.isWaiting else { return false }
        rendererEndedForHang = false
        exitRecovery.cancel()
        return true
    }

    /// Runs the way out that waited for the renderer's end, on the new renderer.
    ///
    /// - Returns: True when an action ran.
    func runHungExit() -> Bool {
        guard let action = hungExit.take() else { return false }
        action()
        return true
    }
}
