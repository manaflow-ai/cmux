import AppKit
@testable import CmuxNextActions
@testable import CmuxNextApp
import CmuxNextDesign
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing

/// The vertical tabs rows of the tab bar's menu: Turn On / Turn Off Vertical Tabs sets `tabs.verticalTabs` for
/// every workspace (Lucas 2026-12-05: "clicking Turn on vertical tabs should just make it a global setting"), so
/// the menu shows no Use Vertical Tabs for All Workspaces row. Auto-Expand Tabs on Hover is a checked toggle of its
/// setting, Collapse Tabs reads Expand Tabs while the lists are collapsed, and the rows that act on a vertical list
/// leave a strip's menu.
@MainActor @Suite(.serialized)
struct VerticalTabsMenuTests {
    struct Fixture {
        let services: AppServices
        let design: DesignSettings
        let store: WorkspaceVerticalTabs
        var registry: ActionRegistry { services.registry }
    }

    /// The app's actions, with the vertical tabs ones on a design and a store of their own.
    static func fixture() throws -> Fixture {
        _ = NSApplication.shared
        let services = AppServices(environment: AppEnvironment.current([:]))
        AppActions.bind(services)
        var context = AppActionContext(services: services)
        let design = DesignSettings()
        context.design = design
        let store = WorkspaceVerticalTabs(defaults: try #require(UserDefaults(testSuiteName: "VerticalTabsMenuTests.\(UUID().uuidString)")))
        VerticalTabsActions(host: context, store: store).bind(into: services.registry)
        return Fixture(services: services, design: design, store: store)
    }

    /// The all-workspaces action stays bound for the palette, as a checked toggle of the same setting.
    @Test func useVerticalTabsForAllWorkspacesIsACheckedToggleOfTheSetting() throws {
        let f = try Self.fixture()
        let action = try #require(f.registry.action(for: VerticalTabsActions.allWorkspaces))
        #expect(action.targetState?(ActionInvocation()) == false)
        #expect(f.registry.perform(VerticalTabsActions.allWorkspaces))
        #expect(f.design.verticalTabs)
        #expect(f.registry.action(for: VerticalTabsActions.allWorkspaces)?.targetState?(ActionInvocation()) == true)
        #expect(f.registry.action(for: VerticalTabsActions.allWorkspaces)?.paletteState?() == true)
        #expect(f.registry.perform(VerticalTabsActions.allWorkspaces))
        #expect(!f.design.verticalTabs)
    }

    /// A host with one pane, in workspace `ws_here`, and settings of its own.
    final class OnePaneHost: VerticalTabsHost {
        let design = DesignSettings()
        var writes: [CmuxNextSettings.JSONValue?] = []
        let pane = VerticalTabsPane(workspaceID: "ws_here", takesVerticalTabs: true)
        func verticalTabsPane(_ invocation: ActionInvocation) -> VerticalTabsPane? { pane }
        var focusedVerticalTabsPane: VerticalTabsPane? { pane }
        func verticalTabsSettingRefusal(_ path: [String]) -> String? { nil }
        func writeVerticalTabsSetting(_ label: String, _ path: [String], _ value: CmuxNextSettings.JSONValue?) { writes.append(value) }
    }

    /// Turn On Vertical Tabs turns the setting on, so every workspace shows the list, not the pane's workspace alone.
    @Test func turnOnVerticalTabsSetsTheSettingForEveryWorkspace() throws {
        _ = NSApplication.shared
        let (registry, host) = (ActionRegistry.standard(), OnePaneHost())
        let store = WorkspaceVerticalTabs(defaults: try #require(UserDefaults(testSuiteName: "VerticalTabsMenuTests.\(UUID().uuidString)")))
        VerticalTabsActions(host: host, store: store).bind(into: registry)
        #expect(registry.perform(VerticalTabsActions.toggle))
        #expect(host.design.verticalTabs && host.writes == [.bool(true)], "the setting, written to cmux.json")
        #expect(PaneVerticalTabs.shown(unless: false, store: store, design: host.design) != nil, "a pane of any workspace shows the list")
        #expect(registry.action(for: VerticalTabsActions.toggle)?.targetTitle?(ActionInvocation()) == "Turn Off Vertical Tabs")
        #expect(registry.perform(VerticalTabsActions.toggle))
        #expect(!host.design.verticalTabs && host.writes.count == 2)
    }

    @Test func autoExpandOnHoverIsACheckedToggleOfItsSetting() throws {
        let f = try Self.fixture()
        #expect(f.design.verticalTabsExpandOnHover, "on by default")
        #expect(f.registry.action(for: VerticalTabsActions.expandOnHover)?.targetState?(ActionInvocation()) == true)
        #expect(f.registry.perform(VerticalTabsActions.expandOnHover))
        #expect(!f.design.verticalTabsExpandOnHover)
        #expect(f.registry.action(for: VerticalTabsActions.expandOnHover)?.targetState?(ActionInvocation()) == false)
    }

    @Test func collapseTabsReadsExpandTabsWhileCollapsed() throws {
        let f = try Self.fixture()
        #expect(f.registry.action(for: VerticalTabsActions.collapse)?.targetTitle?(ActionInvocation()) == nil, "the catalog's Collapse Tabs")
        #expect(f.registry.perform(VerticalTabsActions.collapse))
        #expect(f.store.isCollapsed)
        #expect(f.registry.action(for: VerticalTabsActions.collapse)?.targetTitle?(ActionInvocation()) == "Expand Tabs")
        #expect(f.registry.action(for: VerticalTabsActions.collapse)?.paletteTitle?() == "Expand Tabs")
        #expect(f.registry.perform(VerticalTabsActions.collapse))
        #expect(!f.store.isCollapsed)
    }

    /// A pane with no vertical list (here: none shown) offers no Collapse Tabs or Auto-Expand Tabs on Hover;
    /// Turn On Vertical Tabs stays. No menu shows Use Vertical Tabs for All Workspaces: Turn On does its work. The
    /// pane's own rows stay in More.
    @Test func aStripsMenuLeavesOutTheRowsOfAVerticalList() throws {
        let f = try Self.fixture()
        let menu = f.registry.makeTabStripMenu(target: ActionTargetRef(kind: .pane, id: "p_none"))
        let ids = menu.items.compactMap { ActionRegistry.menuRun(of: $0)?.id.rawValue }
        #expect(ids.contains(VerticalTabsActions.toggle.rawValue))
        #expect(!ids.contains(VerticalTabsActions.allWorkspaces.rawValue))
        #expect(!ids.contains(VerticalTabsActions.collapse.rawValue))
        #expect(!ids.contains(VerticalTabsActions.expandOnHover.rawValue))
        let more = try #require(menu.items.last?.submenu, "the strip's earlier rows stay in More")
        func all(_ menu: NSMenu) -> [String] {
            menu.items.flatMap { (ActionRegistry.menuRun(of: $0).map { [$0.id.rawValue] } ?? []) + ($0.submenu.map(all) ?? []) }
        }
        #expect(all(more).contains("splitRight"))
    }

    @Test func anEmptyTabBarMenuKeepsItsMachineScopeOnEveryRow() throws {
        let f = try Self.fixture()
        let menu = f.registry.makeTabStripMenu(target: ActionTargetRef(kind: .pane, id: "p_remote"), machineID: "ssh-remote")
        func all(_ menu: NSMenu) -> [ActionMenuPayload] {
            menu.items.flatMap { item in
                let own = (item.representedObject as? ActionMenuPayload).map { [$0] } ?? []
                return own + (item.submenu.map(all) ?? [])
            }
        }
        let payloads = all(menu)
        #expect(!payloads.isEmpty)
        #expect(payloads.allSatisfy { $0.targetMachineID == "ssh-remote" })
    }
}
