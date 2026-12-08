public import CmuxNextBrowser
import Foundation

/// The provider endpoint, from the daemon. Nil until the daemon offers it;
/// the provider then stays idle until `credentialsChanged()`.
@MainActor
public protocol ProviderCredentialsSource: AnyObject {
    func providerCredentials() async -> ProviderCredentials?
}

/// Every browser tab the app renders. Read inside Observation tracking:
/// a change to any observable state the getter reads makes the provider
/// diff the list again (`tab.announced`, `tab.navigated`, `tab.gone`).
/// State that is not observable is pushed with `refreshTabs(_:)` for the tabs it changed.
@MainActor
public protocol ProviderTabSource: AnyObject {
    var providerTabs: [ProviderTab] { get }
    /// Whether the source announces tab `targetID`, from that tab's own facts now. A source whose list follows its
    /// model later (the app's: one main-actor turn) answers before the list holds the tab; the provider asks it for
    /// a popup whose announce has not left yet. Called outside Observation tracking.
    func isDrivable(_ targetID: String) -> Bool
    /// Tab `targetID` of the list that `providerTabs` gave last, with its facts as they are now; nil when that list
    /// does not hold it. One tab's read, with no read of another tab: the provider asks it for the tabs of a pushed
    /// change (`refreshTabs(_:)`). Called outside Observation tracking.
    func providerTab(_ targetID: String) -> ProviderTab?
    /// The questions tab `targetID`'s page asks now (`BrowserTab.pendingPrompts`) and those of the popup windows its
    /// pages opened, read inside Observation tracking: the provider tells the agent that drives the tab
    /// (`BrowserHostProvider+Prompts`). The read must also observe the page's coming and going (a Chromium page is
    /// made asynchronously; an agent-driven tab's page is rebuilt), else a page made after the watch started is never
    /// seen (the app reads its page install counter, only while the tab exists, so a closed tab leaves no counter
    /// slot behind), and the popup windows' opening and closing.
    func prompts(ofTab targetID: String) -> ProviderTabPrompts
}

extension ProviderTabSource {
    /// A source whose list is exact: the tab is in it.
    public func isDrivable(_ targetID: String) -> Bool { providerTabs.contains { $0.targetID == targetID } }
    /// A source that keeps no table by id: the tab's entry of the list.
    public func providerTab(_ targetID: String) -> ProviderTab? { providerTabs.first { $0.targetID == targetID } }
    /// A source with no pages: no prompts.
    public func prompts(ofTab targetID: String) -> ProviderTabPrompts { ProviderTabPrompts() }
}

/// The extension access of a CEF tab, read inside Observation tracking
/// (the profile's extension store and the page URL are observable).
@MainActor
public protocol ProviderAccessSource: AnyObject {
    func access(forTab targetID: String) -> ProviderTabAccess
}

/// What tab `targetID`'s pages ask now (`ProviderTabSource.prompts(ofTab:)`): its own page's prompts, and those of the
/// popup windows its pages opened (a sign-in popup is no tab an agent can drive, so the agent that drives its opener
/// is told).
public struct ProviderTabPrompts {
    public var page: [BrowserPrompt]
    public var popups: [BrowserPrompt]

    public init(page: [BrowserPrompt] = [], popups: [BrowserPrompt] = []) {
        self.page = page
        self.popups = popups
    }
}
