public import CmuxNextCompat
public import CmuxNextBrowserCore; public import CmuxNextWakeups
public import Foundation
public import WebKit

/// One WebKit tab the driver may drive, as the App layer lists it.
public struct AutomationTab {
    public let tab: any BrowserAutomationWebKitTab
    /// The workspace or window that shows the tab (`windowId` on the wire).
    public let windowID: String
    /// Whether the tab is the selected tab of its pane.
    public let isActive: Bool
    public let openerID: BrowserTabID?

    public init(tab: any BrowserAutomationWebKitTab, windowID: String, isActive: Bool, openerID: BrowserTabID? = nil) {
        self.tab = tab
        self.windowID = windowID
        self.isActive = isActive
        self.openerID = openerID
    }
}

/// What the driver needs from the App layer, which owns tabs and layout
/// (the workspace store owns tab records; the App renders pages). The App
/// fills it; tests use a fake. Opening never changes focus or selection
/// unless the caller passes `focus` (OWNERSHIP-PRINCIPLES "Clients are
/// projections").
@MainActor
public protocol AutomationTabProvider: AnyObject {
    /// WebKit tabs of the session's workspace first, then (with `all`) of
    /// every other workspace and window.
    func automationTabs(all: Bool) -> [AutomationTab]
    /// Opens a background WebKit tab beside the session's caller (`place`),
    /// else in the focused pane.
    func openAutomationTab(url: URL?, place: AutomationTabPlace) async throws -> any BrowserAutomationWebKitTab
    /// Closes a tab the session opened or claimed.
    func closeAutomationTab(_ id: BrowserTabID)
    /// A session's end closes tab `id` (either engine), which the session created and did not
    /// keep (`tabs.close {reason: session_end}`): through the store, not offered by Reopen Closed.
    /// False when the app keeps the tab (not one of its drivable tabs, or a daemon that cannot
    /// mark the close).
    /// Answers once the store no longer lists the tab (bounded), so the
    /// host's tab list is current when the close returns.
    func endSessionTab(_ id: String) async -> Bool
    /// Selects a tab in its pane; only for calls with origin `user` or `focus`.
    func activateAutomationTab(_ id: BrowserTabID)
    /// Keeps a tab that no pane shows rendering in a window nobody sees, so
    /// trusted input, animation frames, focus and snapshots work. Nothing is
    /// shown and no focus moves. True when the tab moved into a window now.
    func keepRendering(_ tab: any BrowserAutomationWebKitTab) async -> Bool
    /// Restores tab `targetID` when it hibernated (its WebKit page was closed
    /// to free memory) and waits for the page, bounded, so a call on it finds
    /// a live page instead of no tab. Nothing is shown and no focus moves.
    func wakeIfHibernated(_ targetID: String) async
    /// Whether agents may drive tab `targetID` (either engine).
    func isDrivable(_ targetID: String) -> Bool
    /// The cookie store of a persistent WebKit profile (`cookies.restore`),
    /// or nil when the profile is gone or private.
    func cookieStore(profile: BrowserProfileID) -> WKHTTPCookieStore?
}

public extension AutomationTabProvider {
    /// An App with no render window: hidden tabs stay as they are.
    func keepRendering(_ tab: any BrowserAutomationWebKitTab) async -> Bool { false }
    /// An App whose tabs never hibernate.
    func wakeIfHibernated(_ targetID: String) async {}
    /// An App that lists only WebKit tabs.
    func isDrivable(_ targetID: String) -> Bool { automationTabs(all: true).contains { $0.tab.id.rawValue == targetID } }
    /// An App that knows only its tabs: the store of an open tab of the profile.
    func cookieStore(profile: BrowserProfileID) -> WKHTTPCookieStore? {
        automationTabs(all: true).map(\.tab).first {
            $0.profileID == profile && $0.webView.configuration.websiteDataStore.isPersistent
        }?.webView.configuration.websiteDataStore.httpCookieStore
    }
}
