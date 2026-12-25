public import CmuxNextBrowserCore
public import CmuxNextDaemon
import CmuxNextRemoteLocalhost
public import Foundation

/// Tabs opened for a sign-in callback (``RemoteLocalhostService/expectCallbackPage(_:machine:port:owner:current:closePending:)``).
extension RemoteLocalhostService {
    /// `base` with the store and navigation guard for `tab` showing `url`:
    /// a loopback URL of a remote machine gets the derived store (its
    /// requests go through the proxy); any other URL of a remote tab keeps
    /// the profile's store and may not navigate to loopback, so this Mac's
    /// localhost is never reached silently. Nil when the proxy failed to
    /// start (the caller shows the failure instead of loading).
    ///
    /// A sign-in callback tab is decided here, around every way to configure a page: a new one goes into
    /// ``routedConfiguration(for:url:base:)``. Asked again after the wait, which a sign-in can end in.
    public func configuration(for tab: TabModel, url: URL?, base: BrowserTabConfiguration) async -> BrowserTabConfiguration? {
        guard callbackBindingAllows(url, in: tab.id) else { return nil }
        let routed = await routedConfiguration(for: tab, url: url, base: base)
        return callbackBindingAllows(url, in: tab.id) ? routed : nil
    }

    package func isSignInApprovalTab(_ key: String) -> Bool { boundTabs[key]?.callback != nil }

    package func allowsSignInCallback(_ url: URL, in key: String) -> Bool {
        boundTabs[key]?.callback?.allows(url) == true
    }

    /// Whether tab `key` may show `url` as far as its sign-in callback goes: a tab opened for one has no localhost
    /// page but that callback. Any other tab, and any page that is not on localhost, is not decided here.
    func callbackBindingAllows(_ url: URL?, in key: String) -> Bool {
        guard let callback = boundTabs[key]?.callback, let url, LoopbackHost(url: url)?.isLoopback == true else { return true }
        return callback.allows(url)
    }
}
