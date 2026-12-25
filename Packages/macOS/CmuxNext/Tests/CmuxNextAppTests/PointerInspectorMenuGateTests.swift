import AppKit
import CmuxNextActions
import CmuxNextAgentPane
@testable import CmuxNextApp
import CmuxNextDesign
import Testing

/// Inspect Element (#24707, the UI pointer inspector) is a feature Leo asked for (ask-5077a4ec48),
/// so it ships on: the agent pane's own menu offers it (the chat's catalog menu does not, so it shows once), and leaves it out once Debug
/// Settings' "UI pointer inspector" is turned off. The tab bar's + names no object and never offers it.
@MainActor @Suite(.serialized) struct PointerInspectorMenuGateTests {
    private static let inspector: ActionID = "agentPane.togglePointerInspector"

    /// Every row's action in `menu` and its submenus.
    private func ids(_ menu: NSMenu) -> [String] {
        menu.items.flatMap { item -> [String] in
            (ActionRegistry.menuRun(of: item).map { [$0.id.rawValue] } ?? []) + (item.submenu.map(ids) ?? [])
        }
    }

    private func rows(for context: ActionMenuContext, inspector on: Bool?, inMenus: Bool = true,
                      entries: [ContextMenuEntry]? = nil) -> [String] {
        let wasInMenus = DesignSettings.shared.pointAtElementInMenus
        DesignSettings.shared.pointAtElementInMenus = inMenus
        defer { DesignSettings.shared.pointAtElementInMenus = wasInMenus }
        TunableStore.shared.activate(file: nil)
        TunableStore.shared.register([AgentPaneTunables.pointerInspector.descriptor])
        TunableStore.shared.set(AgentPaneTunables.pointerInspector.key, on.map(TunableValue.bool))
        defer { TunableStore.shared.set(AgentPaneTunables.pointerInspector.key, nil) }
        let registry = ActionRegistry.standard()
        registry.context = ActionContext(rawValue: .max)
        // The gate applies to a bound action, as AgentHandlers binds it first.
        registry.bind(Self.inspector, invoke: { _ in })
        AgentHandlers.gatePointerInspectorMenuRows(in: registry)
        let target = context == .agentChat ? ActionTargetRef(kind: .tab, id: "tab_chat") : ActionTargetRef(kind: .pane, id: "p")
        return ids(registry.makeContextMenu(for: context, target: target, entries: entries))
    }

    @Test func theInspectorIsOnByDefault() {
        #expect(AgentPaneTunables.pointerInspector.defaultValue == true)
    }

    /// The agent pane's native menu has its own Point at Element… row (AgentPaneContextMenu's inspect row),
    /// so the chat's catalog menu, which that menu appends on empty space, has none: one row, not two
    /// (Leo dogfooding the menu redesign, 2026-12-06).
    @Test func theAgentChatMenuLeavesPointAtElementToThePanesOwnRow() {
        for on in [nil, true, false] as [Bool?] {
            #expect(!rows(for: .agentChat, inspector: on).contains(Self.inspector.rawValue))
        }
    }

    /// Leo 2026-12-10: "flag the point at element in context menus as a dev feature and have it normally off".
    /// A menu that lists Point at Element… shows it only with Settings > Developer's switch on. The short pane menu
    /// lists it never (#76346).
    @Test func itsRowShowsOnlyWithTheDeveloperSwitch() {
        let listed = [ContextMenuEntry.action(Self.inspector)]
        #expect(!rows(for: .pane, inspector: true, inMenus: false, entries: listed).contains(Self.inspector.rawValue))
        #expect(rows(for: .pane, inspector: true, inMenus: true, entries: listed).contains(Self.inspector.rawValue))
        #expect(!rows(for: .pane, inspector: false, inMenus: true, entries: listed).contains(Self.inspector.rawValue))
        #expect(!rows(for: .pane, inspector: true, inMenus: true).contains(Self.inspector.rawValue))
    }

    @Test func theNewTabMenuNeverOffersInspectElement() {
        for on in [nil, true, false] as [Bool?] {
            let rows = rows(for: .newTab, inspector: on)
            #expect(!rows.contains(Self.inspector.rawValue), "\(rows)")
            #expect(rows.first == "newSurface", "\(rows)")
        }
    }
}
