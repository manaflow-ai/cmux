import Foundation
import os

extension CEFTab {

    public func setPasswordFillAllowedByProfile(_ allowed: Bool) {
        if passwordFill.setAllowedByProfile(allowed) { applyPasswordFill() }
    }

    /// Every agent action calls it: the first marks the tab; each one refuses WebAuthn again after the person took it.
    public func markAgentDriven() {
        webAuthnAgentActs = true
        markAgentReading()
        applyWebAuthnRefusal()
    }

    /// Every agent read calls it: the first marks the tab (no saved password fills, the agent URL guard); a read
    /// refuses no WebAuthn, so a page the person took (``allowWebAuthnForPerson()``) keeps their passkeys while the
    /// agent watches it.
    public func markAgentReading() {
        guard !isAgentDriven else { return }
        isAgentDriven = true
        applyPasswordFill()
        applyHistoryActor()
        CEFAgentURLGuard.applyShimGuard(self)
        CEFAgentURLGuard.leave(self, committedURL ?? state.url)
    }

    func applyPasswordFill() { CEFPasswordFill.apply(self) }

    /// RFD 0125 D5: an agent's visits never colour the person's links as visited. As on WebKit
    /// (`WebKitVisitedLinks`), the mark is the tab's for the rest of its life.
    func applyHistoryActor() { CEFHistoryActor.apply(self) }
}

/// Marks an agent tab's browser through the fork's cmux_tab_set_history_actor (API 37, manaflow-ai/cef#50): its
/// visits are recorded as Chromium's actor source and add no visited links. Applied when a live tab is first marked
/// and again when its browser attaches (a tab marked before its browser exists); its popups inherit the mark in the
/// fork. A fork without the call keeps adding visited links, as before; the history row still names the agent.
enum CEFHistoryActor {
    static func apply(_ tab: CEFTab) {
        guard tab.isAgentDriven, let browserID = tab.browserID, tab.runtime.state == .ready,
              let set = tab.runtime.shim?.tabSetHistoryActor else { return }
        if set(browserID, 1) != 1 {
            tab.runtime.logger.notice("history actor not set for browser \(browserID, privacy: .public): fork took no mark")
        }
    }
}

/// Sends a tab's `PasswordFillState` decision through the fork's
/// cmux_tab_set_password_fill (API 15), again on attach for a page that was
/// still being created; an older fork has no switch to turn.
enum CEFPasswordFill {
    static func apply(_ tab: CEFTab) {
        guard let browserID = tab.browserID, tab.runtime.state == .ready,
              let value = tab.passwordFill.nextSwitchValue(agentDriven: tab.isAgentDriven) else { return }
        if tab.runtime.shim?.setPasswordFill(browserID, value) != 1, value == 0 {
            // Fails open on a fork without the switch; say so (no URL or value in the line).
            tab.runtime.logger.notice("password fill stays on for browser \(browserID, privacy: .public): fork has no switch")
        }
    }
}
