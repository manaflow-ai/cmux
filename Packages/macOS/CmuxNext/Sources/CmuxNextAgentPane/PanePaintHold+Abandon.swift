public import AppKit
import CmuxNextPages

extension PanePaintHold {
    /// Ends an active hold when a switch moves directly to a ready `target` view (not another hold):
    /// retires the abandoned `incoming` view BEFORE restoring its unseen/alpha state so it never flashes
    /// or doubles text over the pane, and keeps `outgoing` live in place when `target === outgoing`
    /// (switching back to the tab that stayed drawn).
    public func abandon(keeping target: NSView?, release retireView: (NSView) -> Void) {
        guard holding else { return }
        token &+= 1
        holding = false
        deadline.cancel()
        let heldOutgoing = outgoing
        let heldIncoming = incoming
        let heldRelease = release
        let after = afterEnd
        release = nil
        ended = nil
        afterEnd = []
        outgoing = nil
        incoming = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        releasePlace()
        // Retire the abandoned incoming view first (while still hidden/unseen at alpha 0) so restoring
        // its unseen placement and alphaValue = 1 never flashes its Chromium child window on screen.
        if let heldIncoming, heldIncoming !== target {
            retireView(heldIncoming)
            showUnseen()
            heldIncoming.alphaValue = 1
            PageWebView.syncChromiumVisibility(in: heldIncoming)
        } else {
            showUnseen()
            if let heldIncoming {
                heldIncoming.alphaValue = 1
                PageWebView.syncChromiumVisibility(in: heldIncoming)
            }
        }
        // Only retire `outgoing` when switching to a different tab; returning to `outgoing` keeps it live in place.
        if let heldOutgoing, heldOutgoing !== target {
            if let heldRelease { heldRelease(heldOutgoing) } else { retireView(heldOutgoing) }
            after.forEach { $0() }
        }
        CATransaction.commit()
        #if DEBUG || CMUX_BENCH_HOOKS // dev-nightly: bench/debug paint-hold journal mirrors PanePaintHold.end/handOff
        journalEnd("abandon", incoming: heldIncoming)
        #endif
    }

    /// Resolves any active hold during a pane swap: hands off to another hold, silently abandons when
    /// switching to a ready view (returning `true`), or ends cleanly when idle.
    public func resolveSwap(holds: Bool, kept: NSView?, target: NSView?, release: (NSView) -> Void) -> Bool {
        if holds, kept != nil { handOff(remove: release); return false }
        if kept != nil { abandon(keeping: target, release: release); return true }
        end(); return false
    }
}
