import Foundation
import Testing
@testable import CmuxNextAgentPane

struct AgentPaneCloudHybridKeepCountRequestTests {
    private static let method = "cloud.hybrid.keepCount"

    private static func request(_ params: [String: Any]? = nil) -> AgentPaneRequest {
        AgentPaneRequest(body: params.map { ["method": method, "params": $0] } ?? ["method": method])
    }

    @Test func decodesTheRequestAndRegistersTheMethod() throws {
        let params: [String: Any] = ["plan": "plus", "kept": 2, "on": false]
        let request = Self.request(params)
        let parsed = try #require(AgentPaneCloudHybridKeepCountRequest(method: Self.method, params: params))
        #expect(request == .cloudHybridKeepCount(parsed))
        #expect(request.description == "cloudHybridKeepCount")
        #expect(AgentPaneCloudHybridKeepCountRequest.methods == [Self.method])
        #expect(AgentPageOps.methods[Self.method] == Self.method)
    }

    @Test func acceptsAnAbsentPlanAndRefusesInvalidFacts() {
        #expect(Self.request(["kept": 0, "on": true]).description == "cloudHybridKeepCount")
        for params in [
            ["kept": -1, "on": false],
            ["kept": 1.5, "on": false],
            ["kept": true, "on": false],
            ["kept": 1, "on": false, "plan": ""],
            ["kept": 1, "on": false, "extra": true],
        ] as [[String: Any]] {
            #expect(Self.request(params) == .unsupported(Self.method))
        }
    }
}
