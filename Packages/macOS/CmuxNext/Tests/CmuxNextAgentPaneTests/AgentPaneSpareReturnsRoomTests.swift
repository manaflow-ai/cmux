@testable import CmuxNextAgentPane
import Testing

/// The spare pool's queue with room for closed pages over its capacity (`AgentPaneSpareSlot.returns`).
///
/// Before, a closed untouched New Tab page came back only while the pool held no page. A second after a Cmd-T the
/// pool holds the one it made, so the close was refused ("slot full"), its page was torn down 500 ms later and the
/// next Cmd-T got the pool's young page or none (Aziz's film of 2026-12-07 22:57: Cmd-T, two Cmd-W, Cmd-T, and the
/// last Cmd-T showed an empty page for half a second). The pool still makes only `capacity` pages.
struct AgentPaneSpareReturnsRoomTests {
    @Test func aClosedPageComesBackOverThePoolsOwnPageAndThePoolMakesNoMore() {
        var slot = AgentPaneSpareSlot<String>(capacity: 1, returns: 2)
        slot.parked("made")
        #expect(!slot.shouldWarm, "a full pool asks for another page")
        #expect(slot.takesBack, "a pool that holds its own page refuses a closed one")

        slot.returned("closed 1")
        slot.returned("closed 2")
        #expect(slot.count == 3)
        #expect(!slot.shouldWarm, "pages that came back made the pool ask for a new one")
        #expect(!slot.takesBack, "the pool takes back more closed pages than its room")

        // Past the room a closed page is refused, as every one was before.
        slot.returned("closed 3")
        #expect(slot.count == 3)
        #expect(slot.journal.lines.last?.hasPrefix("over capacity@") == true, "\(slot.journal.lines)")

        // Three Cmd-T in a row are served from what is there, oldest first.
        #expect(slot.take() == "made")
        #expect(slot.take() == "closed 1")
        #expect(slot.take() == "closed 2")
        #expect(slot.take() == nil)
        #expect(slot.shouldWarm, "an empty pool asks for no page")
    }

    @Test func thePagesOverCapacityLeaveYoungestFirstAndThePoolsOwnStays() {
        var slot = AgentPaneSpareSlot<String>(capacity: 1, returns: 2)
        slot.parked("made")
        slot.returned("closed 1")
        slot.returned("closed 2")
        #expect(slot.takeSurplus() == "closed 2")
        #expect(slot.takeSurplus() == "closed 1")
        #expect(slot.takeSurplus() == nil, "a page within the capacity was taken as surplus")
        #expect(slot.peek == "made")
        let kinds = slot.journal.lines.map { $0.split(separator: "@")[0] + ":" + $0.split(separator: ":").last! }
        #expect(kinds == ["made:1", "recycled:2", "recycled:3", "retired:2", "retired:1"], "\(slot.journal.lines)")
    }

    @Test func aClosedPageFillsAnEmptyPoolAsBefore() {
        var slot = AgentPaneSpareSlot<String>(capacity: 1, returns: 2)
        slot.returned("closed")
        #expect(slot.count == 1)
        #expect(!slot.shouldWarm, "the pool makes a page beside the closed one it holds")
        #expect(slot.takeSurplus() == nil, "the pool's only page was taken as surplus")
    }

    @Test func withNoRoomAClosedPageComesBackOnlyUnderTheCapacity() {
        var slot = AgentPaneSpareSlot<String>(capacity: 1)
        slot.parked("made")
        #expect(!slot.takesBack)
        slot.returned("closed")
        #expect(slot.count == 1)
        #expect(slot.peek == "made")
    }
}
