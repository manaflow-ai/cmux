@testable import CmuxNextBrowser
import Testing

/// `Network.getAllCookies` lists a partitioned (CHIPS) cookie beside an ordinary one of the same name, Domain and Path.
@MainActor @Suite struct CEFCookiePartitionTests {
    @Test func aPartitionedCookieNeverReadsAsAnOrdinaryOne() {
        let base: [String: Any] = ["name": "sid", "value": "v", "domain": "example.com", "path": "/", "session": true]
        func with(_ more: [String: Any]) -> [String: Any] { base.merging(more) { $1 } }
        let read = CEFCookieStore.parse([
            base,
            with(["partitionKey": ["topLevelSite": "https://other.test", "hasCrossSiteAncestor": true] as [String: Any]]),
            with(["partitionKey": "https://old.test"]),
            with(["partitionKeyOpaque": true]),
        ])
        #expect(read.map(\.partitionSite) == [nil, "https://other.test", "https://old.test", ""])
        #expect(read.map(\.partitionCrossSiteAncestor) == [false, true, false, false])
    }
}
