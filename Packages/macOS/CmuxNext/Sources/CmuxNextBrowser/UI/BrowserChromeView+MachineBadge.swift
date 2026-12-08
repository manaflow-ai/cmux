import Foundation

extension BrowserChromeView {
    /// Shows the machine chip for the page's current URL
    /// (plans/cmux-next/remote-localhost.md section 6), and a Cloud browser tab's egress switch for it
    /// (`BrowserChromeTabState.egressSwitch`).
    func updateMachineBadge() {
        updateMachineBadge(for: effectiveState(for: tab.state))
    }

    func updateMachineBadge(for state: BrowserTabState) {
        let url = Self.omnibarURL(for: state)
        let badge = machineBadge?(url)
        addressBar.setMachineBadge(badge?.text, help: badge?.help)
        addressBar.setEgressSwitch(boundState?.egressSwitch?(url))
    }
}
