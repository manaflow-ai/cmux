import AppKit
import CmuxNextTestSupport
import Testing
@testable import CmuxNextAgentPane

@Suite(.serialized, .closesItsWindows)
@MainActor
struct AgentPaneSessionInfoMachineDropdownTests {
    @Test func menuOnlyMachineRowIsInteractiveDropdown() throws {
        let raw: [String: Any] = [
            "open": true, "width": 320.0, "top": 28.0, "side": 0.0, "label": "Session Info",
            "sections": [[
                "id": "environment", "group": "where", "title": "Environment",
                "bare": true, "open": true, "foldable": false,
                "rows": [[
                    "id": "machine", "symbol": "desktopcomputer", "title": "studio-mac", "trailing": "Local",
                    "menuLabel": "Place",
                    "menu": [["label": "Move to Cloud (cloud-home)", "action": "environment.machine:move-cloud:peer:cloud-home"]],
                ]],
            ]],
        ]
        let model = try #require(AgentPaneSessionInfoModel.decode(raw))
        let store = AgentPaneSessionInfoStore()
        let panel = AgentPaneSessionInfoPanel(store: store)
        panel.frame = CGRect(x: 0, y: 0, width: 320, height: 240)
        store.update(model)
        panel.layoutSubtreeIfNeeded()
        func all(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(all) }
        let content = try #require(all(panel).compactMap { $0 as? AgentPaneSessionInfoContent }.first)
        let machine = try #require(content.lines.first { $0.line.title == "studio-mac" })
        #expect(machine.acceptsFirstResponder)
        #expect(machine.accessibilityRole() == .popUpButton)
        #expect(machine.line.menu.map(\.label) == ["Move to Cloud (cloud-home)"])
        // The trailing chevron indicator is owned by the row, so it must not create a duplicate Tab stop or VoiceOver button.
        let nestedButtons = all(machine).compactMap { $0 as? SessionInfoButtonView }
        #expect(nestedButtons.count == 1)
        #expect(!nestedButtons[0].acceptsFirstResponder)
        #expect(!nestedButtons[0].isAccessibilityElement())
    }
}
