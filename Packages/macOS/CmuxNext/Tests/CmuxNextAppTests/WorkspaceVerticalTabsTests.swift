import CmuxNextDesign
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// Collapse Tabs is one choice for every workspace and survives a relaunch. Which workspaces show vertical tabs is
/// the `tabs.verticalTabs` setting alone: a choice per workspace that an earlier build stored is dropped.
@MainActor @Suite struct WorkspaceVerticalTabsTests {
    static func defaults() -> UserDefaults {
        let name = "WorkspaceVerticalTabsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func collapseSurvivesARelaunch() {
        let defaults = Self.defaults()
        let store = WorkspaceVerticalTabs(defaults: defaults)
        #expect(!store.isCollapsed)
        store.setCollapsed(true)
        #expect(WorkspaceVerticalTabs(defaults: defaults).isCollapsed)
    }

    /// An earlier build's workspace that turned vertical tabs off for itself stayed horizontal after the setting went
    /// on, with no row left to change it.
    @Test func anEarlierBuildsChoicePerWorkspaceIsDropped() {
        let defaults = Self.defaults()
        defaults.set([["workspace": "ws_a", "vertical": false]], forKey: "workspaces.verticalTabs")
        let design = DesignSettings()
        design.verticalTabs = true
        let store = WorkspaceVerticalTabs(defaults: defaults)
        #expect(defaults.object(forKey: "workspaces.verticalTabs") == nil)
        #expect(PaneVerticalTabs.shown(unless: false, store: store, design: design) != nil, "every pane follows the setting")
        #expect(PaneVerticalTabs.shown(unless: true, store: store, design: design) == nil, "a pane with no strip shows no list")
        design.verticalTabs = false
        #expect(PaneVerticalTabs.shown(unless: false, store: store, design: design) == nil)
    }
}
