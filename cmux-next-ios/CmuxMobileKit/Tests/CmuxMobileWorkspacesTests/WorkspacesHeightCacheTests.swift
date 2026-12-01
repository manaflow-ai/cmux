#if os(iOS)
import CmuxMobileModel
import Foundation
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces list keeps its measured row heights per text size (WS-18): a person who
/// switches text size and back gets the first size's heights again, with no row measured twice.
@MainActor @Suite struct WorkspacesHeightCacheTests {
    static func item(_ id: String, branch: String? = "main") -> WorkspacesListItem {
        let ws = Workspace(id: id, macID: "mac-1", title: "agent \(id)", directory: "~/p", branch: branch, tabs: [],
                           lastActivityAt: Date(timeIntervalSince1970: 1_000_000))
        return .row(WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    /// At an accessibility size each row has a height of its own; below them, rows share one per
    /// shape. Both come back when the person returns to the size they were measured at.
    @Test func aTextSizeSwitchedBackToKeepsItsHeights() {
        let cache = WorkspacesHeightCache()
        let row = WorkspacesHeightCache.Key(id: "ws.w1", item: Self.item("w1"))
        cache.textSize = .accessibilityLarge
        cache.store(row, width: 390, height: 140)
        cache.textSize = .large
        #expect(cache.height(row, width: 390) == nil, "a height measured at another size was used")
        cache.store(row, width: 390, height: 60)
        cache.textSize = .accessibilityLarge
        #expect(cache.height(row, width: 390) == 140, "switching text size dropped the accessibility size's heights")
        cache.textSize = .large
        #expect(cache.height(row, width: 390) == 60, "switching text size dropped the default size's heights")
    }
}
#endif
