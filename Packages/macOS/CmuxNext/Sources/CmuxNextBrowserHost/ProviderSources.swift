import Foundation

/// The provider endpoint, from the daemon. Nil until the daemon offers it;
/// the provider then stays idle until `credentialsChanged()`.
@MainActor
public protocol ProviderCredentialsSource: AnyObject {
    func providerCredentials() async -> ProviderCredentials?
}

/// Every browser tab the app renders, followed per tab while a host is linked (`followTabs`): one tab's change
/// reports that tab only, and a change of a workspace's tab list reports the tabs that came and left, so the work
/// of one change never grows with the session (2,957 tabs in one person's session: before, any page's title or
/// load progress re-read and compared every tab). State that is not observable is pushed with `refreshTabs(_:)`
/// for the tabs it changed.
@MainActor
public protocol ProviderTabSource: AnyObject {
    /// Every listed tab now, in list order: a read of each tab, with no observation. For a change that names no
    /// tab (`refreshTabs()`), never for one tab's change.
    var providerTabs: [ProviderTab] { get }
    /// Starts following the listed tabs (a host linked): returns every listed tab now, in list order, with each CEF
    /// tab's extension access; then `changed` gets each later change until `stopFollowingTabs()`. Called outside
    /// Observation tracking. A source whose list never changes keeps the default: its tabs, no later change.
    func followTabs(_ changed: @escaping @MainActor (ProviderTabDelta) -> Void) -> [ProviderListedTab]
    /// Stops following (the link dropped): nothing is observed for the provider until the next `followTabs`.
    func stopFollowingTabs()
    /// Whether the source announces tab `targetID`, from that tab's own facts now. A source whose list follows its
    /// model later (the app's: one main-actor turn) answers before the list holds the tab; the provider asks it for
    /// a popup whose announce has not left yet. Called outside Observation tracking.
    func isDrivable(_ targetID: String) -> Bool
    /// Tab `targetID` of the listed tabs, with its facts as they are now; nil when the list does not hold it. One
    /// tab's read, with no read of another tab: the provider asks it for the tabs of a pushed change
    /// (`refreshTabs(_:)`). Called outside Observation tracking.
    func providerTab(_ targetID: String) -> ProviderTab?
}

extension ProviderTabSource {
    /// A source whose list never changes: its tabs now, with no access (the provider asks `ProviderAccessSource`).
    public func followTabs(_ changed: @escaping @MainActor (ProviderTabDelta) -> Void) -> [ProviderListedTab] {
        providerTabs.map { ProviderListedTab(tab: $0, access: nil) }
    }
    public func stopFollowingTabs() {}
    /// A source whose list is exact: the tab is in it.
    public func isDrivable(_ targetID: String) -> Bool { providerTabs.contains { $0.targetID == targetID } }
    /// A source that keeps no table by id: the tab's entry of the list.
    public func providerTab(_ targetID: String) -> ProviderTab? { providerTabs.first { $0.targetID == targetID } }
}

/// One listed tab with the extension access of a CEF tab (nil: not a CEF tab, or a source that leaves the access
/// to `ProviderAccessSource`).
public nonisolated struct ProviderListedTab: Hashable, Sendable {
    public var tab: ProviderTab
    public var access: ProviderTabAccess?

    public init(tab: ProviderTab, access: ProviderTabAccess?) {
        self.tab = tab
        self.access = access
    }
}

/// What changed in a followed source's tabs: the tabs that came or whose facts may have changed (their facts now),
/// in list order, and the ids of the tabs that left the list.
public nonisolated struct ProviderTabDelta: Sendable {
    public var changed: [ProviderListedTab]
    public var gone: [String]

    public init(changed: [ProviderListedTab], gone: [String] = []) {
        self.changed = changed
        self.gone = gone
    }
}

/// The extension access of a CEF tab, asked for a tab of a pushed change (`refreshTabs(_:)`) and for a listed tab
/// its source gave no access for. A followed source reports a change of the access itself (`followTabs`).
@MainActor
public protocol ProviderAccessSource: AnyObject {
    func access(forTab targetID: String) -> ProviderTabAccess
}
