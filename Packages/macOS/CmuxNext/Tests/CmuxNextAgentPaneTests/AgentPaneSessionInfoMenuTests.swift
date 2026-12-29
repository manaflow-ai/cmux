import CmuxNextAgentPane
import Foundation
import Testing

@Suite("AgentPaneSessionInfoMenu")
struct AgentPaneSessionInfoMenuTests {
    @Test func buttonMenuItemDecodesSubtitleSymbolAndSectionMetadata() throws {
        let json = #"{"label":"Move to workstation-1","subtitle":"Connected","symbol":"server.rack","action":"environment.machine:move-remote:peer:workstation-1","disabled":false,"separatorBefore":true,"sectionTitle":"Remote"}"#
        let decoded = try JSONDecoder().decode(AgentPaneSessionInfoModel.Button.self, from: Data(json.utf8))
        #expect(decoded.label == "Move to workstation-1")
        #expect(decoded.subtitle == "Connected")
        #expect(decoded.symbol == "server.rack")
        #expect(decoded.action == "environment.machine:move-remote:peer:workstation-1")
        #expect(decoded.disabled == false)
        #expect(decoded.separatorBefore == true)
        #expect(decoded.sectionTitle == "Remote")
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
