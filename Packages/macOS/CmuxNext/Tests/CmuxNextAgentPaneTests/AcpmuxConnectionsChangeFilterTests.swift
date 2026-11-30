import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The Cloud key sync reads the connection state and each credential again on every
/// `_acpmux/connections.changed` it hears. A daemon that repeated the same state on each failed
/// credential read looped with it at the round trip (about 540 app requests a minute): the
/// watch passes on only notes whose state changed.
@Suite struct AcpmuxConnectionsChangeFilterTests {
    private func note(_ params: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "_acpmux/connections.changed", "params": params])
    }

    @Test func aRepeatedStateIsOneChange() throws {
        let filter = ConnectionsChangeFilter()
        let state: [String: Any] = ["connections": [["id": "chatgpt", "enabled": true, "signed_in": false]], "order": ["chatgpt"]]
        let passed = try (0..<40).filter { _ in filter.isNew(try note(state)) }.count
        #expect(passed == 1)
    }

    @Test func keyOrderIsNotAChangeButAValueIs() throws {
        let filter = ConnectionsChangeFilter()
        #expect(filter.isNew(try note(["a": 1, "b": ["x": true]])))
        #expect(!filter.isNew(try JSONSerialization.data(withJSONObject: ["params": ["b": ["x": true], "a": 1], "method": "m"])))
        #expect(filter.isNew(try note(["a": 2, "b": ["x": true]])))
        // Back to an earlier state is a change too.
        #expect(filter.isNew(try note(["a": 1, "b": ["x": true]])))
    }

    @Test func anUnreadableNoteStillCounts() {
        let filter = ConnectionsChangeFilter()
        #expect(filter.isNew(Data("not json".utf8)))
        #expect(filter.isNew(Data("not json".utf8)))
    }
}
