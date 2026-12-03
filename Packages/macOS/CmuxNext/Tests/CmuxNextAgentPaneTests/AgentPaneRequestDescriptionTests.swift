import Foundation
import Testing

@testable import CmuxNextAgentPane

@Suite struct AgentPaneRequestDescriptionTests {
    @Test func launchStageAcceptsOnlyNamedMilestonesAndNumericTimes() {
        let method = "pane.launchChatStage"
        let valid = AgentPaneRequest(body: ["method": method, "params": ["stage": "snapshot_removed", "epochMs": 1532.5]])
        #expect(valid == .launchChatStage(.snapshotRemoved, at: Date(timeIntervalSince1970: 1.5325)))

        for params: [String: Any] in [
            ["stage": "arbitrary", "epochMs": 1532.5],
            ["stage": "snapshot_removed", "epochMs": true],
            ["stage": "snapshot_removed", "epochMs": -1]
        ] {
            #expect(AgentPaneRequest(body: ["method": method, "params": params]) == .unsupported(method))
        }
    }

    @Test func descriptionsNeverIncludeAssociatedUserContent() {
        let secret = "secret-user-content-123"
        let requests: [AgentPaneRequest] = [
            .unsentDraft(secret),
            .newChatLeftover(secret),
            .newChatLeftoverTaken(secret),
            .typeAhead(secret),
            .shellRun(command: secret, cwd: "/tmp/\(secret)"),
            .openPreview(URL(string: "http://127.0.0.1/?token=\(secret)")!),
        ]

        for request in requests {
            #expect(!String(describing: request).contains(secret))
            #expect(!String(reflecting: request).contains(secret))
            #expect(!request.debugDescription.contains(secret))
            #expect(Array(Mirror(reflecting: request).children).isEmpty)
            var dumped = ""
            dump(request, to: &dumped)
            #expect(!dumped.contains(secret))
        }
    }

    @Test func descriptionKeepsTheCaseNameOnly() {
        #expect(String(describing: AgentPaneRequest.ready) == "ready")
    }
}
