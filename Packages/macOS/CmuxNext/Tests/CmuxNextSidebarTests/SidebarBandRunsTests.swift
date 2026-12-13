@testable import CmuxNextSidebar
import Foundation
import Testing

/// A band section's items are cut into runs where its groups sit among them in the document's order
/// (`SidebarBandRuns`): a pinned workspace placed after the last pinned group draws under it, not above every
/// group. A band with no group between its items is one run under the section's own key, as it always was, and a
/// run's key names only the section and the group it follows, so an item that moves between runs renames no block.
struct SidebarBandRunsTests {
    static let pinned = "sec_pinned"

    static func runs(_ items: [String], groups: Set<String> = [], order: [String]) -> SidebarBandRuns {
        SidebarBandRuns(section: pinned, items: items, groups: groups, order: order)
    }

    @Test func aBandWithNoOrderIsOneRunUnderTheSectionsKey() {
        let band = Self.runs(["a", "b", "c"], groups: ["g"], order: [])
        #expect(band.runs == [.init(key: Self.pinned, after: nil, items: ["a", "b", "c"])])
    }

    @Test func aBandWhoseGroupsFollowItsItemsIsOneRunUnderTheSectionsKey() {
        let band = Self.runs(["a", "b", "c"], groups: ["g", "h"], order: ["a", "b", "c", "g", "h"])
        #expect(band.runs == [.init(key: Self.pinned, after: nil, items: ["a", "b", "c"])])
    }

    @Test func aGroupBetweenTwoItemsCutsTheBandThere() {
        let band = Self.runs(["a", "b", "c"], groups: ["g"], order: ["a", "g", "b", "c"])
        #expect(band.runs == [
            .init(key: Self.pinned, after: nil, items: ["a"]),
            .init(key: "sec_pinned|after:g", after: "g", items: ["b", "c"]),
        ])
    }

    @Test func anItemAfterTheLastGroupDrawsUnderIt() {
        let band = Self.runs(["a", "b"], groups: ["g", "h"], order: ["a", "g", "h", "b"])
        #expect(band.runs == [
            .init(key: Self.pinned, after: nil, items: ["a"]),
            .init(key: "sec_pinned|after:h", after: "h", items: ["b"]),
        ])
    }

    @Test func theLeadingRunStaysWhenAGroupLeadsTheBand() {
        // The section's header, its padding and its empty drop zone are the leading block's: it is there with no item.
        let band = Self.runs(["a", "b"], groups: ["g"], order: ["g", "a", "b"])
        #expect(band.runs == [
            .init(key: Self.pinned, after: nil, items: []),
            .init(key: "sec_pinned|after:g", after: "g", items: ["a", "b"]),
        ])
    }

    @Test func twoGroupsWithNoItemBetweenThemMakeNoEmptyRun() {
        let band = Self.runs(["a", "b"], groups: ["g", "h"], order: ["a", "g", "h", "b"])
        #expect(band.runs.map(\.after) == [nil, "h"])
        #expect(band.runs.allSatisfy { $0.after == nil || !$0.items.isEmpty })
    }

    @Test func aGroupThatListsNoRowsHereCutsNothing() {
        // `h` is another window's or another space's: this window draws no header for it, so the items around it
        // are one run.
        let band = Self.runs(["a", "b", "c"], groups: ["g"], order: ["a", "g", "b", "h", "c"])
        #expect(band.runs == [
            .init(key: Self.pinned, after: nil, items: ["a"]),
            .init(key: "sec_pinned|after:g", after: "g", items: ["b", "c"]),
        ])
    }

    @Test func anItemTheOrderDoesNotNameStaysWithTheItemBeforeIt() {
        // An item the client places in the block (one anchored after a document item) is in no order.
        let band = Self.runs(["first", "a", "b", "anchored", "c"], groups: ["g"], order: ["a", "g", "b", "c"])
        #expect(band.runs == [
            .init(key: Self.pinned, after: nil, items: ["first", "a"]),
            .init(key: "sec_pinned|after:g", after: "g", items: ["b", "anchored", "c"]),
        ])
    }

    @Test func anItemTheBlockDoesNotDrawIsInNoRun() {
        // A hidden item, or one `keep` left out: the order still names it.
        let band = Self.runs(["a", "c"], groups: ["g"], order: ["a", "hidden", "g", "gone", "c"])
        #expect(band.runs.flatMap(\.items) == ["a", "c"])
        #expect(band.run(of: "hidden") == nil)
        #expect(band.run(of: "c")?.after == "g")
    }

    @Test func everyItemIsInOneRunAndTheRunsKeepTheBlocksOrder() {
        let items = (0..<40).map { "i\($0)" }
        var order: [String] = []
        for (index, item) in items.enumerated() {
            if index % 7 == 3 { order.append("g\(index)") }
            order.append(item)
        }
        let groups = Set(order.filter { $0.hasPrefix("g") })
        let band = Self.runs(items, groups: groups, order: order)
        #expect(band.runs.flatMap(\.items) == items)
        #expect(Set(band.runs.map(\.key)).count == band.runs.count)
        #expect(band.runs.count == 1 + groups.count)
    }

    // MARK: Keys

    @Test func anItemThatMovesFromOneRunToAnotherRenamesNoBlock() {
        let before = Self.runs(["a", "b", "c", "d"], groups: ["g", "h"], order: ["a", "b", "g", "c", "h", "d"])
        // `b` dragged under `g`; then `c` dragged to the end.
        let middle = Self.runs(["a", "b", "c", "d"], groups: ["g", "h"], order: ["a", "g", "b", "c", "h", "d"])
        let after = Self.runs(["a", "b", "d", "c"], groups: ["g", "h"], order: ["a", "g", "b", "h", "d", "c"])
        #expect(before.runs.map(\.key) == [Self.pinned, "sec_pinned|after:g", "sec_pinned|after:h"])
        #expect(middle.runs.map(\.key) == before.runs.map(\.key))
        #expect(after.runs.map(\.key) == before.runs.map(\.key))
        #expect(middle.run(of: "b")?.key == "sec_pinned|after:g")
        #expect(after.run(of: "c")?.key == "sec_pinned|after:h")
    }

    @Test func aRunThatEmptiesGoesAndTheOthersKeepTheirKeys() {
        let before = Self.runs(["a", "b", "c"], groups: ["g", "h"], order: ["a", "g", "b", "h", "c"])
        // `b`, the only item under `g`, dragged to the top.
        let after = Self.runs(["b", "a", "c"], groups: ["g", "h"], order: ["b", "a", "g", "h", "c"])
        #expect(before.runs.map(\.key) == [Self.pinned, "sec_pinned|after:g", "sec_pinned|after:h"])
        #expect(after.runs.map(\.key) == [Self.pinned, "sec_pinned|after:h"])
    }

    @Test func aGroupThatMovesTakesNoRunsKeyButItsOwn() {
        // `g` dragged from between `a` and `b` to between `c` and `d`: the leading run and the run under `h` keep
        // their keys; the items now under `g` are the ones that follow it.
        let before = Self.runs(["a", "b", "c", "d"], groups: ["g", "h"], order: ["a", "g", "b", "h", "c", "d"])
        let after = Self.runs(["a", "b", "c", "d"], groups: ["g", "h"], order: ["a", "b", "h", "c", "g", "d"])
        #expect(before.runs.map(\.key) == [Self.pinned, "sec_pinned|after:g", "sec_pinned|after:h"])
        #expect(after.runs.map(\.key) == [Self.pinned, "sec_pinned|after:h", "sec_pinned|after:g"])
        #expect(after.run(of: "b")?.key == Self.pinned)
        #expect(after.run(of: "d")?.key == "sec_pinned|after:g")
    }

    @Test func aKeyNamesItsSectionAndTheGroupItFollows() {
        let later = SidebarBandRuns.key(section: Self.pinned, after: "grp_work")
        #expect(SidebarBandRuns.key(section: Self.pinned, after: nil) == Self.pinned)
        #expect(SidebarBandRuns.section(ofKey: Self.pinned) == Self.pinned)
        #expect(SidebarBandRuns.group(ofKey: Self.pinned) == nil)
        #expect(SidebarBandRuns.section(ofKey: later) == Self.pinned)
        #expect(SidebarBandRuns.group(ofKey: later) == "grp_work")
        #expect(later != Self.pinned)
    }

    // MARK: The projection's field

    @Test func theProjectedSectionReadsItsOrder() throws {
        let json = Data(#"{"type":"band","items":[],"order":["itm_a","grp_work","itm_b"]}"#.utf8)
        let section = try JSONDecoder().decode(SidebarDocWire.ProjectedSection.self, from: json)
        #expect(section.order == ["itm_a", "grp_work", "itm_b"])
    }

    @Test func aProjectedSectionWithoutTheFieldStillDecodes() throws {
        // The reducer leaves the field out for a band that holds nothing, and one made before the field has none.
        let json = Data(#"{"type":"band","items":[]}"#.utf8)
        let section = try JSONDecoder().decode(SidebarDocWire.ProjectedSection.self, from: json)
        #expect(section.order == nil)
    }
}
