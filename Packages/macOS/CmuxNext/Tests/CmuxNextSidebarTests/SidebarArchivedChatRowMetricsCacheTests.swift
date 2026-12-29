import AppKit
@testable import CmuxNextSidebar
import Foundation
import Testing

/// Verifies that ``SidebarArchivedChatRowView`` caches line height and detail label width across repeated
/// layout passes and skips detail measurement on Show More rows.
@MainActor @Suite struct SidebarArchivedChatRowMetricsCacheTests {
    @Test func cachesLineHeightAndDetailWidthAcrossRepeatedLayouts() throws {
        let row = SidebarArchivedChatRowView()
        row.frame = NSRect(x: 0, y: 0, width: 260, height: SidebarArchivedChatRowView.height)
        let now = Date()
        row.configure(SidebarArchivedChat(id: "c1", title: "Ship release", project: "cmux",
                                          archivedAt: now.addingTimeInterval(-3600)), now: now)

        row.layoutSubtreeIfNeeded()
        let firstHeight = try #require(row.cachedLineHeight)
        let firstDetail = try #require(row.cachedDetailWidth)
        #expect(firstHeight.height > 0)
        #expect(firstDetail.width > 0)

        row.frame.size.width = 220
        row.needsLayout = true
        row.layoutSubtreeIfNeeded()
        #expect(row.cachedLineHeight?.key == firstHeight.key)
        #expect(row.cachedDetailWidth?.key == firstDetail.key)
        #expect(row.cachedDetailWidth?.width == firstDetail.width)
    }

    @Test func showMoreRowSkipsDetailWidthMeasurement() throws {
        let row = SidebarArchivedChatRowView()
        row.frame = NSRect(x: 0, y: 0, width: 260, height: SidebarArchivedChatRowView.height)
        row.configureShowMore(hidden: 7)
        row.layoutSubtreeIfNeeded()
        #expect(row.cachedLineHeight != nil)
        #expect(row.cachedDetailWidth == nil)
    }
}
