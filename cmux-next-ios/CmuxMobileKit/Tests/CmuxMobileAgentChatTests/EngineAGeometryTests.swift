import CoreGraphics
import Foundation
import Testing
@testable import CmuxMobileAgentChat

/// Engine A's geometry (`chat.engine` = A): row frames from precomputed heights, updated per section,
/// and the anchor math that keeps the row being read in place when rows above it change.
@MainActor
@Suite struct EngineAGeometryTests {
    private func row(_ id: String, _ height: CGFloat, gap: CGFloat = 10, exact: Bool = true) -> EngineAGeometry.Row {
        EngineAGeometry.Row(id: id, gap: gap, height: height, exact: exact)
    }

    private func make() -> EngineAGeometry {
        let geometry = EngineAGeometry()
        geometry.trailingGap = 24
        geometry.set([
            (id: "t1", rows: [row("a", 100), row("b", 50)]),
            (id: "t2", rows: [row("c", 200)]),
        ])
        return geometry
    }

    @Test func rowTopsAreTheGapsAndHeightsAboveThem() {
        let geometry = make()
        #expect(geometry.top(of: "a") == 10)
        #expect(geometry.top(of: "b") == 120)
        #expect(geometry.top(of: "c") == 180)
        #expect(geometry.contentHeight == CGFloat(180 + 200 + 24))
        #expect(geometry.indexPath(of: "c") == IndexPath(item: 0, section: 1))
        #expect(geometry.id(at: IndexPath(item: 1, section: 0)) == "b")
    }

    @Test func aHeightChangeMovesOnlyWhatIsBelowAndVersionsOnlyItsSection() {
        let geometry = make()
        _ = geometry.contentHeight
        let t1 = geometry.section("t1")!.version
        let t2 = geometry.section("t2")!.version
        #expect(geometry.setHeight("b", 80, exact: true))
        #expect(geometry.top(of: "a") == 10)
        #expect(geometry.top(of: "c") == 210)
        #expect(geometry.section("t1")!.version != t1, "the changed section is rebuilt")
        #expect(geometry.section("t2")!.version == t2, "a section below keeps its frames (only its top moved)")
        #expect(!geometry.setHeight("b", 80.1, exact: true), "a sub-quarter-point change is no change")
    }

    @Test func aPrependMovesTheReaderRowByExactlyWhatCameInAbove() {
        let geometry = make()
        // The reader is on row c (its top is in the viewport).
        let anchor = geometry.anchor(top: 150, bottom: 900)!
        #expect(anchor.id == "c")
        geometry.set([
            .init(id: "t0", rows: [row("z", 300), row("y", 40, gap: 6)]),
            .init(id: "t1", rows: nil),
            .init(id: "t2", rows: nil),
        ])
        let moved = geometry.top(of: "c")! - anchor.top
        #expect(moved == CGFloat(10 + 300 + 6 + 40), "the offset moves by the page's height, so c stays on screen where it was")
    }

    @Test func aGrowingRowAboveTheReaderMovesTheAnchorByItsGrowth() {
        let geometry = make()
        let anchor = geometry.anchor(top: 170, bottom: 900)!
        #expect(anchor.id == "c")
        geometry.setHeight("a", 160, exact: true)
        #expect(geometry.top(of: "c")! - anchor.top == 60)
    }

    @Test func aRowTallerThanTheScreenIsItsOwnAnchor() {
        let geometry = EngineAGeometry()
        geometry.set([(id: "t", rows: [row("long", 2000), row("next", 50)])])
        // Inside the long row, no other row's top on screen: the long row holds the place.
        let anchor = geometry.anchor(top: 400, bottom: 1200)!
        #expect(anchor.id == "long")
    }

    @Test func keptSectionsNeedNoRowsAndKeepTheirVersion() {
        let geometry = make()
        _ = geometry.contentHeight
        let t1 = geometry.section("t1")!.version
        #expect(!geometry.set([.init(id: "t1", rows: nil), .init(id: "t2", rows: nil)]), "nothing changed")
        geometry.set([.init(id: "t1", rows: nil), .init(id: "t2", rows: [row("c", 200), row("d", 30)])])
        #expect(geometry.section("t1")!.version == t1)
        #expect(geometry.top(of: "d") == CGFloat(180 + 200 + 10))
    }

    @Test func aRowThatMovesToANewFirstTurnIsFoundThere() {
        let geometry = EngineAGeometry()
        geometry.set([(id: "t1", rows: [row("session-start", 46), row("a", 100)])])
        // An older page lands: the session line moves into its first turn.
        geometry.set([
            .init(id: "t0", rows: [row("session-start", 46), row("p", 80)]),
            .init(id: "t1", rows: [row("a", 100)]),
        ])
        #expect(geometry.indexPath(of: "session-start") == IndexPath(item: 0, section: 0))
        #expect(geometry.indexPath(of: "a") == IndexPath(item: 0, section: 1))
        #expect(geometry.rowCount == 3)
    }

    @Test func aSectionThatLeavesTakesItsRows() {
        let geometry = make()
        geometry.set([.init(id: "t2", rows: nil)])
        #expect(!geometry.contains("a"))
        #expect(geometry.top(of: "c") == 10)
        #expect(geometry.contentHeight == CGFloat(10 + 200 + 24))
    }

    @Test func visibleRowsAreFoundByTheirFrames() {
        let geometry = make()
        #expect(geometry.rows(from: 115, to: 190).map(\.id) == ["b", "c"], "a ends at 110")
        #expect(geometry.rows(from: 171, to: 179).map(\.id) == [], "the gap above c holds no row")
        #expect(geometry.firstRow(below: 111)?.id == "b")
        #expect(geometry.newestRows(2) == ["c", "b"])
    }

    @Test func theTrailingGapFollowsTheLastSection() {
        let geometry = make()
        let before = geometry.contentHeight
        geometry.trailingGap = 18
        #expect(geometry.contentHeight == before - 6)
        geometry.set([.init(id: "t1", rows: nil), .init(id: "t2", rows: nil), .init(id: "t3", rows: [row("e", 20)])])
        #expect(geometry.section("t2")!.height == 210, "t2 is no longer last: no trailing gap")
        #expect(geometry.section("t3")!.height == CGFloat(10 + 20 + 18))
    }
}
