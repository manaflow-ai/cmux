import CmuxNextDesign
import Foundation
import Testing
@testable import CmuxNextAgentPane

/// Leo 2026-12-09: "can you have the swift buttons then the display is in react? the popover/react?" A tool with a
/// click menu says the page draws it (`popup`), and the page says when it closed it (`pane.tabRowTools.popupClosed`).
struct NativeRowPopupDecodingTests {
    private func tool(_ extra: [String: Any]) -> [String: Any] {
        ["id": "chat-menu", "symbol": "ellipsis", "label": "More", "enabled": true, "toggled": false]
            .merging(extra) { _, new in new }
    }

    @Test func aClickMenuThePageDrawsIsAPopup() {
        let rows: [[String: Any]] = [["id": "fork", "label": "Fork", "enabled": true]]
        #expect(AgentPaneTabRowTools.list([tool(["menu": rows, "popup": true])])?.first?.popup == true)
        #expect(AgentPaneTabRowTools.list([tool(["menu": rows])])?.first?.popup == false, "an older page keeps the native menu")
        #expect(AgentPaneTabRowTools.list([tool(["popup": true])])?.first?.popup == false, "nothing to open: a plain press")
        #expect(AgentPaneTabRowTools.list([tool(["menu": rows, "popup": "yes"])]) == nil)
    }

    @Test func thePageSaysWhyItClosed() {
        func request(_ params: [String: Any]) -> AgentPaneRequest {
            AgentPaneRequest(body: ["method": "pane.tabRowTools.popupClosed", "params": params])
        }
        #expect(request(["id": "chat-menu", "reason": "escape"]) == .tabRowToolsPopupClosed(id: "chat-menu", reason: "escape"))
        #expect(request(["id": "chat-menu", "reason": "pick"]) == .tabRowToolsPopupClosed(id: "chat-menu", reason: "pick"))
        #expect(request(["id": "chat-menu", "reason": "nope"]) == .unsupported("pane.tabRowTools.popupClosed"))
        #expect(request(["reason": "escape"]) == .unsupported("pane.tabRowTools.popupClosed"))
    }

    @Test func thePopupEventCarriesTheButtonFrame() {
        let open = AgentPageEvent.tabRowToolPopup(id: "chat-menu", rect: CGRect(x: 10, y: -30, width: 24, height: 24))
        #expect(open.kind == "tabRowToolInvoked")
        #expect(open.value["popup"]?["y"]?.doubleValue == -30)
        let close = AgentPageEvent.tabRowToolPopup(id: "chat-menu", rect: nil)
        #expect(close.value["popup"] == .null)
    }
}
