@testable import CmuxNextKeys
import Foundation
import Testing

@MainActor
struct KeyRequestsSinglePassTests {
    @Test func addReplacesSameNameEnforcesLimitAndHandlesEarlyAbandon() {
        let requests = KeyRequests()
        var outcomes: [String: KeyRequests.Outcome] = [:]

        // Early abandon before add immediately cancels when added.
        requests.abandon("early-1")
        requests.add(id: "early-1", name: "API_KEY", purpose: "test", hosts: [], ttl: nil, requester: "s") { outcomes["early-1"] = $0 }
        #expect(outcomes["early-1"] == .cancelled)
        #expect(requests.requests.isEmpty)

        // Same name replaces earlier waiting request in a single pass.
        requests.add(id: "r1", name: "TOKEN", purpose: "first", hosts: [], ttl: nil, requester: "s") { outcomes["r1"] = $0 }
        requests.add(id: "r2", name: "TOKEN", purpose: "second", hosts: [], ttl: nil, requester: "s") { outcomes["r2"] = $0 }
        #expect(outcomes["r1"] == .cancelled)
        #expect(requests.requests.map(\.id) == ["r2"])

        // Filling past limit evicts oldest waiting requests as cancelled.
        for i in 1...KeyRequests.limit {
            let id = "k-\(i)"
            requests.add(id: id, name: "KEY_\(i)", purpose: "p", hosts: [], ttl: nil, requester: "s") { outcomes[id] = $0 }
        }
        #expect(requests.requests.count == KeyRequests.limit)
        #expect(outcomes["r2"] == .cancelled)
        #expect(requests.request("k-\(KeyRequests.limit)")?.name == "KEY_\(KeyRequests.limit)")

        // Finishing an active request notifies its callback once.
        #expect(requests.finish("k-\(KeyRequests.limit)", .stored(name: "KEY_\(KeyRequests.limit)")))
        #expect(outcomes["k-\(KeyRequests.limit)"] == .stored(name: "KEY_\(KeyRequests.limit)"))
        #expect(!requests.finish("k-\(KeyRequests.limit)", .declined))
    }
}
