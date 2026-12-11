public import Foundation
import Observation

/// Whether vertical tab lists are collapsed to icons (Collapse Tabs): one choice for every workspace, as Chrome
/// keeps one per window, kept in `defaults` so it survives a relaunch.
///
/// Which workspaces show vertical tabs is the `tabs.verticalTabs` setting alone (Lucas 2026-12-05: "clicking Turn on
/// vertical tabs should just make it a global setting"). Earlier builds kept a choice per workspace here (Leo
/// 2026-10-20), which won over the setting; no row sets one now, so `init` drops what they stored and every
/// workspace follows the setting.
///
/// The app makes one at its composition root (`AppServices.workspaceVerticalTabs`) and passes it on;
/// tests make their own.
@MainActor @Observable
public final class WorkspaceVerticalTabs {
    /// Where earlier builds kept each workspace's own choice.
    static let retiredChoicesKey = "workspaces.verticalTabs"
    private static let collapsedKey = "tabs.verticalTabsCollapsed"
    @ObservationIgnored private let defaults: UserDefaults
    /// Vertical tab lists show icons only (Collapse Tabs / Expand Tabs).
    public private(set) var isCollapsed: Bool

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        isCollapsed = defaults.bool(forKey: Self.collapsedKey)
        defaults.removeObject(forKey: Self.retiredChoicesKey)
    }

    public func setCollapsed(_ collapsed: Bool) {
        guard isCollapsed != collapsed else { return }
        isCollapsed = collapsed
        defaults.set(collapsed, forKey: Self.collapsedKey)
    }
}
