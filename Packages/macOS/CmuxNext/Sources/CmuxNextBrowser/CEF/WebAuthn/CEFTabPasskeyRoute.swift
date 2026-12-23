import os

/// Where one tab's passkey requests go: refused while an agent acts in it (``CEFTab/applyWebAuthnRefusal()``), to
/// cmux (`CMUX_WEBAUTHN_MODE_DELEGATE`) while a phone can answer them, else to Chromium's own UI.
@MainActor
struct CEFTabPasskeyRoute {
    let tab: CEFTab

    private var asksPhone: Bool { CEFWebAuthnPrompts.shared.asksPhone }

    /// The tab's browser attached, before any load.
    func attached() {
        tab.applyWebAuthnRefusal()
        if asksPhone { apply() }
    }

    /// The person took the page over from an agent.
    func allowPerson() {
        tab.webAuthnRefused = !tab.setWebAuthnMode(0)
        if asksPhone { apply() }
    }

    /// A popup keeps the refusal of the pane's tab too, whether or not Chromium named its opener
    /// (``CEFOrphanTabs/takePasskeyRefusal(_:)``). The fork copied the mode, but ``attached()`` may have replaced
    /// it, so it is set again.
    func inherit(from opener: CEFTab?) {
        guard !tab.webAuthnRefused, let opener, opener.webAuthnRefused else { return }
        tab.webAuthnRefused = asksPhone ? tab.setWebAuthnMode(1) : true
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
