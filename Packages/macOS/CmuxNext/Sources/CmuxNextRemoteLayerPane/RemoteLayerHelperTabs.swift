public import Foundation

/// Which of cmux's tabs each helper was given (`surface.open`'s `instance`), so it may ask what became of them
/// (`tabs.check`): a closed tab's own record no longer says whose it was. Ids only, and only of tabs that last.
@MainActor
public final class RemoteLayerHelperTabs {
    static let key = "remoteLayer.helperTabs"
    /// The newest tabs kept per helper. One past it is `unknown` to its helper, which then deletes nothing.
    static let limit = 2000

    private let defaults: UserDefaults?
    private var tabs: [String: [String]]

    /// `defaults`: where they are kept; nil for as long as the process (tests).
    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        tabs = defaults?.dictionary(forKey: Self.key) as? [String: [String]] ?? [:]
    }

    /// The tabs `helper` (its id in the person's list) was given, oldest first.
    func given(to helper: String) -> [String] { tabs[helper] ?? [] }

    func give(_ tab: String, to helper: String) {
        guard tabs[helper]?.contains(tab) != true else { return }
        tabs[helper] = Array(((tabs[helper] ?? []) + [tab]).suffix(Self.limit))
        defaults?.set(tabs, forKey: Self.key)
    }
}
