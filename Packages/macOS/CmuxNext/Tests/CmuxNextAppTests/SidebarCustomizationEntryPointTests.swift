import AppKit
@testable import CmuxNextApp
import CmuxNextActions
import CmuxNextSettings
import CmuxNextSettingsWindow
import Testing

@MainActor
struct SidebarCustomizationEntryPointTests {
    @Test func backgroundMenuAndActionOpenTheSameSidebarPage() throws {
        let registry = ActionRegistry.standard()
        var opens: [(String, Bool)] = []
        SettingsCustomizationActions().bind(into: registry, effect: { opens.append(($0, $1)); return .done },
                                            refuse: { Issue.record("unexpected refusal: \($0)") })
        let menu = registry.makeContextMenu(for: .sidebarBackground)
        // Customize Sidebar… sits in the background menu's Options submenu.
        let found = try #require(ActionRegistry.locate("sidebar.customize", in: menu))
        let item = try #require(found.menu.item(at: found.index))
        #expect(item.isEnabled)
        _ = (item.target as? NSObject)?.perform(item.action, with: item)
        #expect(opens.count == 1)
        #expect(registry.perform("sidebar.customize", invocation: ActionInvocation(origin: .user)))
        #expect(opens.count == 2)
        #expect(opens.allSatisfy { $0.0.hasPrefix("#/settings/sidebar?open=") && $0.1 })
        if opens.count == 2 { #expect(opens[0].0 != opens[1].0) }
    }

    /// A section header's menu ends its View rows with Customize Sidebar…, the one row its layout
    /// tweaks became in the Menu Redesign (Wave 0, Cut 4: "→ single Customize Sidebar…"); it opens
    /// the same Settings > Sidebar page at once.
    @Test func sectionHeaderMenuOpensTheSidebarPage() throws {
        let registry = ActionRegistry.standard()
        // Until the app-ffi re-pin carries the placement (tests/awaiting-repin/fields/sidebar.customize).
        guard registry.descriptor(for: "sidebar.customize")?.surfacePlan.contextMenus.contains(where: { $0.context == .sidebarSection }) == true
        else { return }
        var opens: [(String, Bool)] = []
        SettingsCustomizationActions().bind(into: registry, effect: { opens.append(($0, $1)); return .done },
                                            refuse: { Issue.record("unexpected refusal: \($0)") })
        let menu = registry.makeContextMenu(for: .sidebarSection, target: ActionTargetRef(kind: .sidebarSection, id: "s"))
        let found = try #require(ActionRegistry.locate("sidebar.customize", in: menu))
        #expect(found.menu === menu, "Customize Sidebar… sits at the header menu's top level")
        let item = try #require(found.menu.item(at: found.index))
        #expect(item.isEnabled)
        _ = (item.target as? NSObject)?.perform(item.action, with: item)
        #expect(opens.count == 1)
        #expect(opens.allSatisfy { $0.0.hasPrefix("#/settings/sidebar?open=") && $0.1 })
    }

    @Test func automationDoesNotStealFocus() {
        let registry = ActionRegistry.standard()
        var focus: Bool?
        SettingsCustomizationActions().bind(into: registry, effect: { _, requested in focus = requested; return .done },
                                            refuse: { Issue.record("unexpected refusal: \($0)") })
        #expect(registry.perform("sidebar.customize", invocation: ActionInvocation(origin: .cli)))
        #expect(focus == false)
    }

    @Test func openingSettingsReportsTheThrownError() {
        struct OpeningFailure: Error {}
        let registry = ActionRegistry.standard()
        var refused = false
        SettingsCustomizationActions().bind(into: registry, effect: { _, _ in throw OpeningFailure() },
                                            refuse: { refused = $0 is OpeningFailure })
        #expect(registry.perform("settings.customizeMenus", invocation: ActionInvocation(origin: .user)))
        #expect(refused)
    }

    @Test func repeatOpensUseDistinctRoutes() {
        #expect(SettingsDeepLink.sidebarRoute(open: 1) == "#/settings/sidebar?open=1")
        #expect(SettingsDeepLink.sidebarRoute(open: 1) != SettingsDeepLink.sidebarRoute(open: 2))
    }

    @Test func sidebarPageKeepsTheAdvancedConfigPath() throws {
        let sidebar = try #require(SettingsPageLayout().categories().first { $0.spec.id == "sidebar" })
        #expect(sidebar.spec.actions.contains(.rooms))
        #expect(SettingsSchema.actions(in: .rooms).contains("palette.openCmuxSettingsFile"))
    }
}
