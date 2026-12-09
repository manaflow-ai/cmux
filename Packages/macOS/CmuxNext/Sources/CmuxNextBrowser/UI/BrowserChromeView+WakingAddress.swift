import Foundation

extension BrowserChromeView {
    /// Shows `asleep`'s address while this toolbar's page wakes from hibernation or recreates across stores.
    public func holdAddress(whileWaking asleep: BrowserTabState) {
        guard asleep.url != nil else { return }
        wakingAddress = asleep
        let shown = updateAddress(for: tab.state)
        BrowserWakingAddress.syncTrailingControls(on: self, shown: shown)
        syncToolbarChromeTheme(animated: false)
    }

    /// Writes the omnibar's address and lock for the page's `live` state, or the held one
    /// while the woken page has no real address yet. Returns the state shown.
    @discardableResult
    func updateAddress(for live: BrowserTabState) -> BrowserTabState {
        var shown = live
        if let held = wakingAddress {
            if BrowserWakingAddress.holds(live, holding: held) { shown = held } else { wakingAddress = nil }
        }
        addressBar.update(url: Self.omnibarURL(for: shown), security: PageInfoSite.omnibarSecurity(for: shown))
        return shown
    }

    /// True while a woken page has no address of its own yet.
    static func isWakingAddress(_ state: BrowserTabState) -> Bool {
        BrowserWakingAddress.isWakingAddress(state)
    }
}
