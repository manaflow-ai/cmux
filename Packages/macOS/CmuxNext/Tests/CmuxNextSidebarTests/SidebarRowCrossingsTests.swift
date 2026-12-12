import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// Which rows pass over which when one change of the list moves them (`SidebarRowCrossings`). A workspace whose
/// chat's turn changed goes to the top of its list by itself and slides through the rows above it: it is the one
/// row that passes over others, however many it passes, and rows that only shift (an insert above them, a slot
/// closing) pass over nothing, so the list raises no view for them.
struct SidebarRowCrossingsTests {
    /// Rows of one height in the order `before`, then in the order `after`: the rows in both, with their slots.
    static func crossings(_ before: [String], _ after: [String], height: CGFloat = 28) -> (movers: [String], pairs: Int) {
        let wasAt = Dictionary(uniqueKeysWithValues: before.enumerated().map { ($1, $0) })
        let nowAt = Dictionary(uniqueKeysWithValues: after.enumerated().map { ($1, $0) })
        let kept = before.filter { nowAt[$0] != nil }
        let slots = kept.map { name in
            SidebarRowCrossings.Slot(was: CGFloat(wasAt[name] ?? 0) * height, now: CGFloat(nowAt[name] ?? 0) * height)
        }
        let crossings = SidebarRowCrossings(slots)
        return (crossings.movers.map { kept[$0] }, crossings.pairs)
    }

    @Test func theRowThatGoesToTheTopIsTheOneThatPassesOver() {
        let before = (0..<10).map { "w\($0)" }
        var after = before
        after.insert(after.remove(at: 7), at: 0)
        let found = Self.crossings(before, after)
        // It trades places with the seven rows above it: seven pairs, one mover, and none of the seven is raised.
        #expect(found.movers == ["w7"])
        #expect(found.pairs == 7)
        // The same row sent to the bottom passes over the two under it.
        var down = before
        down.append(down.remove(at: 7))
        #expect(Self.crossings(before, down).movers == ["w7"])
        #expect(Self.crossings(before, down).pairs == 2)
    }

    @Test func rowsThatOnlyShiftPassOverNothing() {
        let before = (0..<10).map { "w\($0)" }
        // A new row above them, a row closed among them, the same list again.
        #expect(Self.crossings(before, ["new"] + before).movers.isEmpty)
        #expect(Self.crossings(before, before.filter { $0 != "w3" }).movers.isEmpty)
        #expect(Self.crossings(before, before).pairs == 0)
        // A long list that only shifts: no pair is looked at.
        let long = (0..<1500).map { "r\($0)" }
        #expect(Self.crossings(long, ["new"] + long).pairs == 0)
    }

    @Test func theFarthestTravellerEndsOnTop() {
        // Three rows go to the top in one change (C, E and H; H first). H passes over every row, E over the rows
        // between, and a and b, which go down three slots, pass over C, which stays: the farthest traveller comes
        // last, so it is raised last and draws above every row it passes.
        let found = Self.crossings(["a", "b", "C", "d", "E", "f", "g", "H"], ["H", "E", "C", "a", "b", "d", "f", "g"])
        #expect(found.movers == ["a", "b", "E", "H"])
        #expect(found.pairs == 13)
    }

    @Test func ofTwoRowsThatSwapTheOneGoingUpPassesOver() {
        #expect(Self.crossings(["a", "b"], ["b", "a"]).movers == ["b"])
        // Rows of different heights: the taller row's neighbor travels farther and passes over it.
        let slots = [SidebarRowCrossings.Slot(was: 0, now: 28), SidebarRowCrossings.Slot(was: 60, now: 0)]
        #expect(SidebarRowCrossings(slots).movers == [1])
        // A row that stays takes no part.
        let tall = [SidebarRowCrossings.Slot(was: 0, now: 28), SidebarRowCrossings.Slot(was: 28, now: 0),
                    SidebarRowCrossings.Slot(was: 56, now: 56)]
        #expect(SidebarRowCrossings(tall).movers == [1])
    }
}
