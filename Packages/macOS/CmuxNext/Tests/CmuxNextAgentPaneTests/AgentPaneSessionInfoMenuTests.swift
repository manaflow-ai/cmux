import CmuxNextAgentPane
import Foundation
import Testing

@Suite("AgentPaneSessionInfoMenu")
struct AgentPaneSessionInfoMenuTests {
    @Test func buttonMenuItemDecodesSubtitleAndSymbol() throws {
        let json = #"{"label":"Move to Local","subtitle":"Studio Mac","symbol":"laptopcomputer","action":"environment.machine:target:local","disabled":false}"#
        let decoded = try JSONDecoder().decode(AgentPaneSessionInfoModel.Button.self, from: Data(json.utf8))
        #expect(decoded.label == "Move to Local")
        #expect(decoded.subtitle == "Studio Mac")
        #expect(decoded.symbol == "laptopcomputer")
        #expect(decoded.action == "environment.machine:target:local")
        #expect(decoded.disabled == false)
    }
}
