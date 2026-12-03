import Foundation
@testable import CmuxNextSidebar
import Testing

/// A grouped row is not pinned (Leo 2026-11-23: "these aren't pinned. they're in a fucking group."): only the Pinned
/// band's top level reads pinned. An in-group mark an older app stored (`extra.pinned`) is carried, never read as a
/// pin, so the row's hover pin reads Pin and Pin moves it to the band (plans/cmux-next/pinning-DESIGN.md).
@Suite struct SidebarDocPinInGroupTests {
    /// Machine section with group `g1` (members `w1` pinned in the group, `w2`), loose `w3`;
    /// Pinned holds `w4` and the pinned group `g2` (member `w5`).
    static let document = Data("""
    {"revision": "7",
     "sections": [
       {"id": "sec_m_s1", "kind": {"type": "machine", "session_id": "s1"}},
       {"id": "sec_pinned", "kind": {"type": "pinned"}}
     ],
     "items": [
       {"id": "g1", "section": "sec_m_s1", "order": "a", "body": {"type": "group", "name": "G"}},
       {"id": "w1", "section": "sec_m_s1", "parent": "g1", "order": "a",
        "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": "ws_1"}}, "extra": {"pinned": true}},
       {"id": "w2", "section": "sec_m_s1", "parent": "g1", "order": "b",
        "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": "ws_2"}}},
       {"id": "w3", "section": "sec_m_s1", "order": "b",
        "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": "ws_3"}}, "extra": {"pinned": true}},
       {"id": "w4", "section": "sec_pinned", "order": "a",
        "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": "ws_4"}},
        "extra": {"unpin_to": {"section": "sec_m_s1", "after": null}}},
       {"id": "g2", "section": "sec_pinned", "order": "b", "body": {"type": "group", "name": "P"}},
       {"id": "w5", "section": "sec_pinned", "parent": "g2", "order": "a",
        "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": "ws_5"}}}
     ]}
    """.utf8)

    @Test func aMemberWithAnOldInGroupPinReadsUnpinned() throws {
        let records = try SidebarDocRecords(document: Self.document)
        #expect(records.items["w1"]?.pinnedInGroup == true)
        #expect(!records.isPinned(item: "w1"), "a grouped row is not pinned: its hover pin reads Pin, never Unpin")
    }

    @Test func anUnpinnedMemberReadsUnpinned() throws {
        let records = try SidebarDocRecords(document: Self.document)
        #expect(!records.isPinned(item: "w2"))
    }

    @Test func theMarkCountsOnlyInsideAGroup() throws {
        let records = try SidebarDocRecords(document: Self.document)
        #expect(records.items["w3"]?.pinnedInGroup == false, "a stale mark on a loose row is not a pin")
        #expect(!records.isPinned(item: "w3"))
    }

    @Test func theBandsTopLevelReadsPinned() throws {
        let records = try SidebarDocRecords(document: Self.document)
        #expect(records.isPinned(item: "w4"))
        #expect(records.isPinned(item: "g2"))
    }

    @Test func aMemberOfAPinnedGroupIsNotPinnedItself() throws {
        // Pin on it moves it to the band's top level.
        let records = try SidebarDocRecords(document: Self.document)
        #expect(!records.isPinned(item: "w5"))
    }

    @Test func aBatchCarriesTheMarkButNoPin() throws {
        var records = try SidebarDocRecords(document: Self.document)
        let batch = Data("""
        {"changes": [{"kind": "state_upsert", "resource": "sidebar_item", "id": "w2",
          "value": {"id": "w2", "section": "sec_m_s1", "parent": "g1", "order": "a5",
                    "body": {"type": "workspace", "ref": {"session_id": "s1", "workspace_id": "ws_2"}}, "extra": {"pinned": true}}}]}
        """.utf8)
        records.apply(batch: batch)
        #expect(records.items["w2"]?.pinnedInGroup == true)
        #expect(!records.isPinned(item: "w2"))
    }
}
