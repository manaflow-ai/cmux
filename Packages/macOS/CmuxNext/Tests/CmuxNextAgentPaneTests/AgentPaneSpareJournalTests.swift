@testable import CmuxNextAgentPane
import Foundation
import Testing

/// The spare queue's journal (``AgentPaneSpareJournal``; `debug.new_tab state` gives it as `events`): one line per
/// event, in order, with the uptime and the pages left. A bench reads the pool's refill time and its dry asks from it.
struct AgentPaneSpareJournalTests {
    /// Each line without its time: `kind:left`.
    private func kinds(_ slot: AgentPaneSpareSlot<String>) -> [String] {
        slot.journal.lines.map { line in "\(line.prefix { $0 != "@" }):\(line.split(separator: ":").last ?? "")" }
    }

    @Test func eachParkHandoutAndDryAskIsOneLineInOrderWithThePagesLeft() {
        var slot = AgentPaneSpareSlot<String>(capacity: 1)
        #expect(slot.take() == nil)
        slot.parked("a")
        slot.parked("b") // past the capacity: refused
        slot.note("painted")
        #expect(slot.take(preferring: { $0 == "a" }) == "a")
        slot.parked("c", as: "recycled")
        #expect(slot.take(serving: { _ in false }) == nil)
        slot.note("refused: slot full")
        #expect(slot.dropAll() == ["c"])
        #expect(kinds(slot) == ["dry:0", "made:1", "over capacity:1", "painted:1", "taken:0", "recycled:1", "none serves:1",
                                "refused: slot full:1", "dropped:0"])
        #expect(slot.journal.total == 9)
    }

    /// The queue's order for a New Tab key (``AgentPaneSpareSlot/take(first:preferring:)``): a page that draws the
    /// key's screen goes first, and of those one at the pane's size; with none that draws it, the order of
    /// ``AgentPaneSpareSlot/take(preferring:)``.
    @Test func aPageThatDrawsTheScreenGoesBeforeOneThatOnlyHasTheSize() {
        var slot = AgentPaneSpareSlot<String>(capacity: 4)
        for page in ["fits", "plain", "draws", "draws and fits"] { slot.parked(page) }
        let draws: (String) -> Bool = { $0.hasPrefix("draws") }, fits: (String) -> Bool = { $0.hasSuffix("fits") }
        #expect(slot.take(first: draws, preferring: fits) == "draws and fits")
        #expect(slot.take(first: draws, preferring: fits) == "draws")
        #expect(slot.take(first: draws, preferring: fits) == "fits")
        #expect(slot.take(first: draws, preferring: fits) == "plain")
        #expect(slot.take(first: draws, preferring: fits) == nil)
        #expect(Array(kinds(slot).suffix(5)) == ["taken:3", "taken:2", "taken:1", "taken:0", "dry:0"])
    }

    @Test func aLineCarriesTheUptimeInMilliseconds() throws {
        var slot = AgentPaneSpareSlot<String>()
        let before = Int(ProcessInfo.processInfo.systemUptime * 1000)
        _ = slot.take()
        let line = try #require(slot.journal.lines.first)
        let stamp = try #require(Int(line.drop { $0 != "@" }.dropFirst().prefix { $0 != ":" }))
        #expect(line.hasPrefix("dry@") && line.hasSuffix(":0"))
        #expect(stamp >= before && stamp <= Int(ProcessInfo.processInfo.systemUptime * 1000) + 1)
    }

    @Test func theNewestEventsAreKeptAndAllAreCounted() {
        var slot = AgentPaneSpareSlot<String>()
        slot.parked("first")
        for _ in 0..<(AgentPaneSpareJournal.limit + 10) { _ = slot.take(serving: { _ in false }) }
        #expect(slot.journal.lines.count == AgentPaneSpareJournal.limit && slot.journal.total == AgentPaneSpareJournal.limit + 11)
        #expect(slot.journal.lines.allSatisfy { $0.hasPrefix("none serves@") }, "the oldest line (the page made) left the kept ones")
    }
}
