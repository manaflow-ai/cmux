import AppKit
@testable import CmuxNextAgentPane
import CmuxNextPages
import Testing

#if DEBUG || CMUX_BENCH_HOOKS
/// The blank-frame counter counts only what a reader could see (verify on ea00197: 285988 ms logged for a hidden
/// pane's inject; a covered cold launch logged nothing).
@Suite("Metal transcript blank clock")
struct AgentPaneMetalBlankClockTests {
    let start = Date(timeIntervalSince1970: 1000)
    func at(_ ms: Double) -> Date { start.addingTimeInterval(ms / 1000) }

    /// A cover up while the page has drawn counts until the half draws a row.
    @Test func aCoverSeenAfterThePageDrewCounts() {
        var clock = AgentPaneMetalBlankClock()
        clock.note(blank: true, seen: false, why: "covered", now: at(0)) // the page has not drawn
        clock.note(blank: true, seen: true, why: "covered: seed", now: at(100))
        clock.note(blank: true, seen: true, why: "later", now: at(400))
        #expect(clock.value?.ms == 300) // under way, to the last time it was noted
        clock.note(blank: false, seen: true, why: "", now: at(1170))
        #expect(clock.value?.ms == 1070)
        #expect(clock.value?.why == "covered: seed")
    }

    /// Time the half spends hidden is not counted: a stretch that ends unseen ends when it was last seen.
    @Test func hiddenTimeIsNotCounted() {
        var clock = AgentPaneMetalBlankClock()
        clock.note(blank: true, seen: true, why: "empty frame", now: at(0))
        clock.note(blank: true, seen: true, why: "empty frame", now: at(20))
        clock.note(blank: true, seen: false, why: "hidden", now: at(285_988))
        #expect(clock.value?.ms == 20)
        clock.note(blank: false, seen: false, why: "", now: at(290_000))
        #expect(clock.value?.ms == 20)
    }

    /// Nothing blank, nothing counted.
    @Test func aDrawnHalfCountsNothing() {
        var clock = AgentPaneMetalBlankClock()
        clock.note(blank: false, seen: true, why: "", now: at(0))
        clock.note(blank: false, seen: true, why: "", now: at(50))
        #expect(clock.value == nil)
    }

    /// Only the side a reader sees counts: not a pane parked off screen in its window (a chat switched away, the New
    /// Tab spare) nor a pane with no chat (verify on 558bb23: "329x891 at 0 of 0, 0 items" logged 38783 ms after a
    /// link opened a split, while the half on screen had its rows).
    @MainActor @Test func onlyTheSideAReaderSeesCounts() {
        let room = CGSize(width: 329, height: 891)
        #expect(AgentPaneMetalBlankClock.seen(chat: true, inSight: true, parked: false, room: room, drawn: true))
        #expect(!AgentPaneMetalBlankClock.seen(chat: true, inSight: true, parked: true, room: room, drawn: true))
        #expect(!AgentPaneMetalBlankClock.seen(chat: false, inSight: true, parked: false, room: room, drawn: true))
        #expect(!AgentPaneMetalBlankClock.seen(chat: true, inSight: false, parked: false, room: room, drawn: true))
        #expect(!AgentPaneMetalBlankClock.seen(chat: true, inSight: true, parked: false, room: .zero, drawn: true))
        #expect(!AgentPaneMetalBlankClock.seen(chat: true, inSight: true, parked: false, room: room, drawn: false))
        // A Metal half inside a pane that waits in the window's parking reads as parked, and no pane is not seen.
        let parking = PageOffscreenParking(frame: NSRect(x: 0, y: 0, width: 800, height: 900))
        let pane = NSView(frame: parking.bounds), half = NSView(frame: NSRect(x: 400, y: 0, width: 329, height: 891))
        parking.addSubview(pane)
        pane.addSubview(half)
        #expect(AgentPaneFramePacer.parkedAway(half))
        #expect(!AgentPaneMetalBlankClock.readerSees(half, pane: nil))
    }
}
#endif
