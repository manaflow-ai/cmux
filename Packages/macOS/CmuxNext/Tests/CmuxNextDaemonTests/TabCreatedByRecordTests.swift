@testable import CmuxNextDaemon
import Foundation
import Testing

/// cmux#76601: a browser tab `cmux tab create browser` (or MCP, or a script) made is the agent's, so its idle,
/// hidden page is discarded (`HibernationPlanner.agentPageMinutes`). The daemon says who made a tab in its
/// `extra.created_by` (created-by-detail-v1); the tab's record carries it to the app's claim of the page.
@MainActor
struct TabCreatedByRecordTests {
    static let snapshot: String = #"{"type":"stream_item","item":{"kind":"snapshot","snapshot":{"#
        + #""workspaces":[{"id":"ws_1","extra":{}},{"id":"ws_2","extra":{}}],"screens":[],"#
        + #""tabs":[{"id":"tab_1_0","extra":{"created_by":{"kind":"agent","session":"sess-a","host":"studio-mac"}}},"#
        + #"{"id":"tab_1_1","extra":{"created_by":{"kind":"script"}}},"#
        + #"{"id":"tab_2_0","extra":{"created_by":{"kind":"person"}}},{"id":"tab_2_1","extra":{"zoom":1.5}}],"#
        + #""extra":{"state":{}}}}}"#

    static func store() throws -> DaemonStore {
        let store = DaemonStore()
        store.apply(snapshot: TabOnlySessionDeltaTests.tree())
        store.apply(.sessionState(try #require(SessionStreamItem.decode(Data(snapshot.utf8)))))
        return store
    }

    @Test func eachTabCarriesWhoMadeIt() throws {
        let store = try Self.store()
        let agent = try #require(store.tab(surface: SurfaceID(rawValue: 10))?.createdBy)
        #expect(agent.kind == .agent)
        #expect(agent.session == "sess-a")
        #expect(agent.host == "studio-mac")
        #expect(store.tab(surface: SurfaceID(rawValue: 11))?.createdBy?.kind == .script)
        #expect(store.tab(surface: SurfaceID(rawValue: 20))?.createdBy?.kind == .person)
        #expect(store.tab(surface: SurfaceID(rawValue: 21))?.createdBy == nil)
    }

    @Test func aRecordWithOnlyItsCreatorIsKept() throws {
        let store = try Self.store()
        let mirror = try #require(store.session.mirror)
        #expect(mirror.tabs[ResourceID(rawValue: "tab_1_1")]?.createdBy?.kind == .script)
        #expect(mirror.tabs[ResourceID(rawValue: "tab_2_0")]?.createdBy?.kind == .person)
    }

    @Test func aDeltaNamingTheCreatorReachesTheTab() throws {
        let store = DaemonStore()
        store.apply(snapshot: TabOnlySessionDeltaTests.tree())
        store.apply(.sessionState(try #require(SessionStreamItem.decode(Data(TabOnlySessionDeltaTests.snapshot.utf8)))))
        #expect(store.tab(surface: SurfaceID(rawValue: 10))?.createdBy == nil)
        let delta = TabOnlySessionDeltaTests.delta(extra: #"{"created_by":{"kind":"script","purpose":"hot-verify"}}"#)
        store.apply(.sessionState(try #require(SessionStreamItem.decode(Data(delta.utf8)))))
        let creator = try #require(store.tab(surface: SurfaceID(rawValue: 10))?.createdBy)
        #expect(creator.kind == .script)
        #expect(creator.purpose == "hot-verify")
    }
}
