import CoreGraphics
@testable import CmuxNextSidebar
import Testing

/// A space swipe holds still the top rows every space shows (Lucas 2026-12-04: the Chief "never changes"): the leading
/// blocks of sections in no one space, up to the first row that belongs to the space.
@MainActor @Suite struct SpaceStillBandTests {
    static func row(_ key: SidebarRowKey, y: CGFloat, height: CGFloat = 28) -> SidebarRow {
        SidebarRow(key: key, y: y, height: height, section: .pinned, group: nil, siblingIndex: 0, parentIndex: nil,
                   isLastInGroup: false, isCollapsed: false, childCount: 0, groupColor: nil)
    }

    static let chief = row(.block("top"), y: 8)
    static let workspace = row(.workspace(WorkspaceID("w1")), y: 40)

    @Test func theChiefStaysAndTheSpaceRowsMove() throws {
        let band = try #require(SpaceStillBand(rows: [Self.workspace, Self.chief], shared: { $0 == "top" }))
        #expect(band.keys == [Self.chief.key])
        #expect(band.bottom == 36)
        #expect(band.next == 40)
        #expect(band.cut == 38)
    }

    @Test func aBlockOfOneSpaceMoves() {
        #expect(SpaceStillBand(rows: [Self.chief, Self.workspace], shared: { _ in false }) == nil)
    }

    @Test func aSharedBlockBelowASpaceRowMoves() throws {
        let lower = Self.row(.block("lower"), y: 72)
        let band = try #require(SpaceStillBand(rows: [Self.chief, Self.workspace, lower], shared: { _ in true }))
        #expect(band.keys == [Self.chief.key])
    }

    @Test func aListOfOnlyStillRowsEndsAtItsLastRow() throws {
        let band = try #require(SpaceStillBand(rows: [Self.chief], shared: { _ in true }))
        #expect(band.next == nil)
        #expect(band.cut == 36)
    }

    @Test func theTopSectionStaysAndPinnedMoves() {
        let chief = LayoutItem(id: LayoutItemID("chief"), ref: LayoutItemRef(kind: LayoutItemRef.appKind, value: "cmux/home"))
        let link = LayoutItem(id: LayoutItemID("link"), ref: LayoutItemRef(kind: LayoutItemRef.urlKind, value: "https://example.com"))
        #expect(SpaceStillBand.isShared(LayoutSection(id: LayoutSectionID("sec_top"), region: .top, items: [chief])))
        #expect(!SpaceStillBand.isShared(LayoutSection(id: SidebarLayoutDocument.pinnedSectionID, region: .top, items: [link])))
        #expect(!SpaceStillBand.isShared(LayoutSection(id: LayoutSectionID("sec_top"), region: .top, room: "work", items: [chief])))
    }
}
