import Foundation
@testable import CmuxNextSidebar
import Testing

/// A batch that folds a group is a fold alone only when the group keeps its place. The records hold no order (the
/// mirror's view does), so a batch that folds a group AND moves it (a fold written the old way, which the daemon
/// follows to the group's old slot; a fold and a pin from the command line) read as a fold alone: the store bumped
/// only its fold revision, no window rebuilt its rows, and the list kept the group at its old place until the next
/// change that rebuilt them.
@Suite struct SidebarDocFoldWithMoveTests {
    /// Machine section with groups `g1` (member `w1`) and `g2`, both open.
    static let document = Data("""
    {"revision": "3",
     "sections": [{"id": "sec_m_s1", "kind": {"type": "machine", "session_id": "s1"}}],
     "items": [
       {"id": "g1", "section": "sec_m_s1", "order": "a", "body": {"type": "group", "name": "One"}},
       {"id": "w1", "section": "sec_m_s1", "parent": "g1", "order": "a",
        "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": "ws_1"}}},
       {"id": "g2", "section": "sec_m_s1", "order": "b", "body": {"type": "group", "name": "Two"}}
     ]}
    """.utf8)

    /// One upsert of `g2`, folded, at `order`.
    static func foldBatch(order: String) -> Data {
        Data("""
        {"revision": "4", "changes": [{"kind": "state_upsert", "resource": "sidebar_item", "id": "g2",
          "value": {"id": "g2", "section": "sec_m_s1", "order": "\(order)",
                    "body": {"type": "group", "name": "Two", "collapsed": true}}}]}
        """.utf8)
    }

    @Test func aFoldThatKeepsThePlaceIsAFoldAlone() throws {
        var records = try SidebarDocRecords(document: Self.document)
        #expect(records.apply(batch: Self.foldBatch(order: "b")) == ["g2": true])
    }

    @Test func aFoldThatMovesTheGroupRedraws() throws {
        var records = try SidebarDocRecords(document: Self.document)
        // `g2` folds and moves before `g1` in one batch: the rows must be rebuilt.
        #expect(records.apply(batch: Self.foldBatch(order: "0")) == nil, "a fold with a move read as a fold alone")
        #expect(records.items["g2"]?.body.groupCollapsed == true)
    }

    @Test func theNextFoldAfterAMoveComparesTheNewPlace() throws {
        var records = try SidebarDocRecords(document: Self.document)
        _ = records.apply(batch: Self.foldBatch(order: "0"))
        let open = Data("""
        {"revision": "5", "changes": [{"kind": "state_upsert", "resource": "sidebar_item", "id": "g2",
          "value": {"id": "g2", "section": "sec_m_s1", "order": "0", "body": {"type": "group", "name": "Two"}}}]}
        """.utf8)
        #expect(records.apply(batch: open) == ["g2": false], "the moved group's place was not kept")
    }

    @Test func aBatchWithNoOrderReadsAsBefore() throws {
        // An older daemon's item without `order`, folded where it stood: a fold alone, as before.
        var records = try SidebarDocRecords(document: Data("""
        {"revision": "1", "sections": [{"id": "sec_m_s1", "kind": {"type": "machine", "session_id": "s1"}}],
         "items": [{"id": "g2", "section": "sec_m_s1", "body": {"type": "group", "name": "Two"}}]}
        """.utf8))
        let batch = Data("""
        {"changes": [{"kind": "state_upsert", "resource": "sidebar_item", "id": "g2",
          "value": {"id": "g2", "section": "sec_m_s1", "body": {"type": "group", "name": "Two", "collapsed": true}}}]}
        """.utf8)
        #expect(records.apply(batch: batch) == ["g2": true])
    }
}
