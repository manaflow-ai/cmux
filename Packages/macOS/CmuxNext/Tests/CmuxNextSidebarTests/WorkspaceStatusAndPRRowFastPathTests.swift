import AppKit
@testable import CmuxNextSidebar
import Testing

@MainActor
struct WorkspaceStatusAndPRRowFastPathTests {
    @Test func workspaceStatusCachesPaintAndLayoutKeysAcrossSteadyState() throws {
        let view = WorkspaceStatusView(frame: NSRect(x: 0, y: 0, width: 220, height: 40))
        let status = SidebarWorkspaceStatus(entries: [
            SidebarWorkspaceStatus.Entry(key: "ci", text: "Checks passing", icon: "checkmark.circle", state: "waiting"),
        ])
        view.configure(status, reservesBar: false)

        view.updateLayer()
        let firstPaint = try #require(view.appliedPaintKey)
        view.layout()
        let firstLayout = try #require(view.appliedLayoutKey)

        // Repeated display/layout passes with unchanged state preserve cached keys.
        view.updateLayer()
        #expect(view.appliedPaintKey == firstPaint)
        view.layout()
        #expect(view.appliedLayoutKey == firstLayout)

        // Resizing invalidates layout key while keeping paint key cached.
        view.frame = NSRect(x: 0, y: 0, width: 260, height: 40)
        view.layout()
        let resizedLayout = try #require(view.appliedLayoutKey)
        #expect(resizedLayout != firstLayout)
        #expect(view.appliedPaintKey == firstPaint)

        // Clearing status resets both caches cleanly.
        view.configure(SidebarWorkspaceStatus(), reservesBar: false)
        view.updateLayer()
        view.layout()
        #expect(view.appliedPaintKey == nil)
        #expect(view.appliedLayoutKey == nil)
    }

    @Test func pullRequestCardRowCachesPaintAndLayoutKeysAcrossRepeatedPasses() throws {
        let row = SidebarPullRequestCardRow(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        let item = SidebarPullRequestItem(
            url: "https://github.com/manaflow-ai/cmux/pull/123",
            repository: "manaflow-ai/cmux",
            number: 123,
            title: "Optimize layout",
            state: .passing,
            additions: 42,
            deletions: 7
        )
        row.configure(item)
        let firstPaint = try #require(row.appliedPaintKey)
        row.layout()
        let firstLayout = try #require(row.appliedLayoutKey)

        row.applyColors()
        #expect(row.appliedPaintKey == firstPaint)
        row.layout()
        #expect(row.appliedLayoutKey == firstLayout)

        // State change invalidates both paint and layout keys.
        let updated = SidebarPullRequestItem(
            url: item.url,
            repository: item.repository,
            number: item.number,
            title: item.title,
            state: .failing,
            additions: 42,
            deletions: 7
        )
        row.configure(updated)
        row.layout()
        #expect(row.appliedPaintKey != firstPaint)
        #expect(row.appliedLayoutKey != firstLayout)
    }
}
