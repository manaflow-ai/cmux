import Foundation
import Testing
@testable import CmuxNextAgentPane

@MainActor
struct AgentPaneCloudHybridKeepCountRequestTests {
    private let method = "cloud.hybrid.keepCount"

    private func request(_ params: Any) -> AgentPaneRequest {
        AgentPaneRequest(body: ["method": method, "params": params])
    }

    @Test func readsTheRustCountWithoutTouchingThePane() async throws {
        let read = request(["plan": "next_plus", "kept": 2, "on": false, "hoursUsed": 41.5] as [String: Any])
        #expect(AgentPageOps.methods[method] == method)
        #expect(read.description == "cloudHybridKeepCount")
        #expect(read.touchCaseName == "cloudHybridKeepCount")
        let model = AgentPaneModel(host: NoHost())
        let reply = await model.respond(to: read)
        #expect(!model.userTouched)
        #expect(JSONSerialization.isValidJSONObject(reply))
        let value = try #require(reply["value"] as? [String: Any])
        #expect(value["plan"] as? String == "plus")
        #expect(value["slots"] as? Int == 3)
        #expect(value["kept"] as? Int == 2)
        #expect(value["hoursUsed"] as? Int == 41)
        let next = try #require(value["next"] as? [String: Any])
        #expect(next["do"] as? String == "keeps")
        #expect(next["after"] as? Int == 3)
    }

    @Test func noPlanPreservesNullFields() async throws {
        let model = AgentPaneModel(host: NoHost())
        let read = request(["kept": 0, "on": false] as [String: Any])
        let reply = await model.respond(to: read)
        let value = try #require(reply["value"] as? [String: Any])
        #expect(value["plan"] is NSNull)
        #expect(value["hoursUsed"] is NSNull)
        let next = try #require(value["next"] as? [String: Any])
        #expect(next["do"] as? String == "startsTrial")
    }

    @Test func refusesMalformedFacts() {
        #expect(AgentPaneCloudHybridKeepCountRequest(method: "cloud.hybrid.other", params: ["kept": 0, "on": false]) == nil)
        #expect(AgentPaneRequest(body: ["method": method]) == .unsupported(method))
        #expect(request("bad") == .unsupported(method))
        let invalid: [[String: Any]] = [
            ["kept": 0], ["on": false], ["kept": true, "on": false], ["kept": 0, "on": 1],
            ["kept": -1, "on": true], ["kept": 1.5, "on": true], ["kept": 4_294_967_296, "on": true],
            ["kept": 1, "on": true, "plan": 1], ["kept": 1, "on": true, "extra": "field"],
            ["kept": 1, "on": true, "hoursUsed": -1], ["kept": 1, "on": true, "hoursUsed": Double.infinity],
        ]
        for params in invalid { #expect(request(params) == .unsupported(method)) }
    }

    @Test func refusesMissingOrMalformedRustReplies() {
        let invalid: [Data?] = [nil, Data("bad".utf8), Data("[]".utf8), Data("{}".utf8),
                                Data(#"{"plan":null,"kept":0,"slots":0,"hoursUsed":null,"hours":null,"window":null,"hoursLow":false,"next":{"do":"keeps"}}"#.utf8)]
        for data in invalid {
            let reply = AgentPaneCloudHybridKeepCountRequest.reply(from: data)
            #expect(reply["ok"] as? Bool == false)
        }
    }

    private actor NoHost: AgentPaneHostProviding {
        func handshake(sessionId: String?) async throws -> AgentPaneHandshake { throw AgentPaneHostError.daemonStopped }
    }
}
