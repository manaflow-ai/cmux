import os

/// Where one tab's passkey requests go: refused while an agent acts in it (``CEFTab/applyWebAuthnRefusal()``), to
/// cmux (`CMUX_WEBAUTHN_MODE_DELEGATE`) while a phone can answer them, else to Chromium's own UI.
@MainActor
struct CEFTabPasskeyRoute {
    let tab: CEFTab

    private var asksPhone: Bool { CEFWebAuthnPrompts.shared.asksPhone }

    /// The tab's browser attached, before any load. A page whose passkeys are refused opened it when `openerRefused`:
    /// the refusal is sent, not only noted, as the fork copies it to a popup and never to the tab of a Command-click
    /// or middle click.
    func attached(openerRefused: Bool) {
        if openerRefused { tab.webAuthnRefused = tab.setWebAuthnMode(1) }
        tab.applyWebAuthnRefusal()
        if asksPhone { apply() }
    }

    /// The person took the page over from an agent.
    func allowPerson() {
        tab.webAuthnRefused = !tab.setWebAuthnMode(0)
        if asksPhone { apply() }
    }

    /// A popup keeps the refusal of the pane's tab too, whether or not Chromium named its opener
    /// (``CEFOrphanTabs/takePasskeyRefusal(_:)``). Always sent: that tab need not be the one whose mode the fork copied.
    func inherit(from opener: CEFTab?) {
        guard !tab.webAuthnRefused, let opener, opener.webAuthnRefused else { return }
        tab.webAuthnRefused = tab.setWebAuthnMode(1)
    }

    /// Sends the tab's requests where they go now. A refused tab stays refused.
    func apply() {
        let runtime = tab.runtime
        guard !tab.webAuthnRefused, let browserID = tab.browserID, runtime.state == .ready, let shim = runtime.shim else { return }
        guard asksPhone else {
            _ = shim.setWebAuthnMode(browserID, 0)
            return
        }
        guard let delegate = shim.webAuthnDelegateTab, delegate(browserID) == 1 else {
            return runtime.logger.error("passkeys: browser \(browserID, privacy: .public) keeps Chromium's passkey UI (fork without API 45)")
        }
    }
}
