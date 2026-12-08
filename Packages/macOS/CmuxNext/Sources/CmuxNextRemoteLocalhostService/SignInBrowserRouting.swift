package import CmuxNextBrowser
package import CmuxNextDaemon
package import Foundation

/// Selects the private Chromium context for approval callbacks and checks
/// whether a replacement page can still be installed after it starts.
@MainActor
package final class SignInBrowserRouting {
    package typealias Configure = @MainActor (TabModel, URL?, BrowserTabConfiguration) async -> BrowserTabConfiguration?

    private let localhost: RemoteLocalhostService?
    private let offTheRecord: OffTheRecordProfiles
    private var queuedReroutes: [String: URL?] = [:]
    package private(set) lazy var callbackProfile = offTheRecord.begin()

    package init(localhost: RemoteLocalhostService?, offTheRecord: OffTheRecordProfiles) {
        self.localhost = localhost
        self.offTheRecord = offTheRecord
    }

    package func configuration(for tab: TabModel?, base: BrowserTabConfiguration,
                               configure: Configure?) async -> BrowserTabConfiguration {
        guard let tab, let configure else { return base }
        let approval = localhost?.isSignInApprovalTab(tab.id) == true
        let localApproval = approval && localhost?.boundMachine(ofTab: tab.id) == nil
        if var routed = await configure(tab, base.initialURL, base) {
            let callback = routed.initialURL.map { localhost?.allowsSignInCallback($0, in: tab.id) == true } ?? false
            if localApproval || (approval && callback) {
                routed.profile = callbackProfile
                routed.restoreState = nil
            }
            if !approval || routed.machineStore == nil || callback { return routed }
        }
        var blank = base
        if localApproval { blank.profile = callbackProfile }
        blank.initialURL = nil
        blank.restoreState = nil
        blank.navigationGuard = .noLoopback
        return blank
    }

    /// What ``configuration(for:base:configure:)`` answers, when that needs nothing asynchronous: for a Chromium page
    /// made in the turn that asks for it (a hibernated tab shown again). A tab with no record, or a cache nothing
    /// routes (`routes` false), keeps `base`, as there. A daemon's tab of this Mac that is no sign-in approval tab, is bound to
    /// no machine and is not proxied takes its profile's own store with the route's navigation guard. Nil: only the
    /// asynchronous route can say (a proxy to start, a machine's store, a sign-in callback), and nothing was claimed.
    /// `restoring` is the caller's closed-history step (`configure`'s first), run last so a nil leaves the history
    /// for the asynchronous route's page.
    package func configurationNow(for tab: TabModel?, base: BrowserTabConfiguration, routes: Bool, proxied: ProxiedBrowserTabs,
                                  restoring: (TabModel, BrowserTabConfiguration) -> BrowserTabConfiguration) -> BrowserTabConfiguration? {
        guard let tab, routes else { return base }
        let url = base.initialURL
        guard let localhost, !ProvisionalTab.isProvisional(surface: tab.surface), !localhost.isSignInApprovalTab(tab.id), localhost.boundMachine(ofTab: tab.id) == nil,
              proxied.plan(for: tab.id, url: url, base: base) == .notProxied,
              case .thisMac = localhost.route(for: tab, engine: .cef, url: url),
              case .profile(let navigationGuard) = localhost.storePlan(for: tab, url: url) else { return nil }
        var configuration = restoring(tab, base)
        configuration.navigationGuard = navigationGuard
        return configuration
    }

    package func replace(for key: String, url: URL?, tabExists: @MainActor () -> Bool,
                         make: @MainActor () async throws -> any BrowserTab,
                         install: @MainActor (any BrowserTab) -> Void) async {
        let callback = url.map { localhost?.allowsSignInCallback($0, in: key) == true } ?? false
        guard let page = try? await make() else { return }
        guard tabExists(), !callback || url.map({ localhost?.allowsSignInCallback($0, in: key) == true }) == true else {
            page.close()
            return
        }
        install(page)
    }

    package func adopt(_ page: any BrowserTab, for key: String) {
        localhost?.adoptPage(page, key: key)
    }

    /// Keeps the latest reroute target requested while a replacement page for `key` is already in flight.
    package func queueReroute(for key: String, url: URL?) {
        queuedReroutes[key] = url
    }

    /// Takes any reroute queued while `key`'s replacement was in flight (`.some(nil)` is a queued blank tab).
    package func takeQueuedReroute(for key: String) -> URL?? {
        queuedReroutes.removeValue(forKey: key)
    }
}
