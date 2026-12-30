import AppKit
import CmuxNextDesign
@testable import CmuxNextTabs
import Testing

/// Verifies ``FolderCornerPlaygroundRow`` and ``ConcentricCornerPlaygroundRow`` cache their
/// layout key across unchanged passes and invalidate on resize.
@MainActor @Suite struct PlaygroundRowsLayoutFastPathTests {
    @Test func folderCornerRowCachesGeometryKeyAndInvalidatesOnResize() throws {
        let row = FolderCornerPlaygroundRow(look: .subtleFirstSidebarLeft)
        row.frame = NSRect(x: 0, y: 0, width: 720, height: FolderCornerPlaygroundRow.preferredHeight)
        row.layout()
        let firstKey = try #require(row.cachedLayoutKey)
        #expect(firstKey.size.width == 720)

        // Repeat layout at identical bounds keeps the cached layout key intact.
        row.layout()
        #expect(row.cachedLayoutKey == firstKey)

        // Resizing updates the cached layout key.
        row.frame = NSRect(x: 0, y: 0, width: 840, height: FolderCornerPlaygroundRow.preferredHeight)
        row.layout()
        #expect(row.cachedLayoutKey?.size.width == 840)
    }

    @Test func concentricCornerRowCachesLayoutKeyAcrossRepeatedPasses() throws {
        let model = TabStripModel(tabs: [], selectedID: nil)
        let strip = TabStripView(model: model)
        let row = ConcentricCornerPlaygroundRow(corners: ConcentricCorners(outer: 10, padding: 2), strip: strip)
        row.frame = NSRect(x: 0, y: 0, width: 720, height: ConcentricCornerPlaygroundRow.preferredHeight)
        row.layout()
        let firstKey = try #require(row.cachedLayoutKey)
        let firstFrames = row.subviews.map(\.frame)

        row.layout()
        #expect(row.cachedLayoutKey == firstKey)
        #expect(row.subviews.map(\.frame) == firstFrames)
    }
}
