import Testing
@testable import CmuxHomeCore

@Suite struct HomeWireReplyTests {
    let mapping = HomeWireMapping()

    @Test func aReplyOnlyRootIsNotExplicitThreadEvidence() throws {
        for explicit in [false, true] {
            let root = explicit ? #", "thread_root":"msg_1""# : ""
            let wire = try #require(HomeWireJSON.parse("""
            {"id":"msg_2","conversation":"conv_1","seq":2,"author":"user_local","parts":[],
             "reply_to":{"message_id":"msg_1","part_index":0}\(root)}
            """))
            let row = try #require(mapping.message(wire))
            #expect(row.threadRoot == MessageID("msg_1"))
            #expect((row.hasExplicitThreadRoot == true) == explicit)
        }
    }
}
