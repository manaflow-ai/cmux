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

    @Test func headerStateTracksAndEncodesMoveTargets() {
        var before = AgentPaneHeaderState(sessionInfo: true)
        var after = before
        #expect(before.shows(after))
        #expect(!AgentPageEvent.headerState(before).value.compactText.contains(#""moveTargets""#))

        after.moveTargets = [AgentPaneMoveTarget(id: "peer:cloud-box", label: "cloud-box", status: "Connected", kind: "ssh")]
        #expect(!before.shows(after))
        let encoded = AgentPageEvent.headerState(after).value.compactText
        #expect(encoded.contains(#""moveTargets""#))
        #expect(encoded.contains(#""peer:cloud-box""#))

        before.moveTargets = after.moveTargets
        #expect(before.shows(after))
    }
}
