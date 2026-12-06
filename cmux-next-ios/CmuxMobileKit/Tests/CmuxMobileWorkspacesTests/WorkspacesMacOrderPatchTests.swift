#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A Mac that tells its sidebar order: its busy agent's title spinner gives the row a new title
/// and a new activity time several times a second. The row keeps its place in the Mac's order, so
/// the list updates that row alone: no whole inbox and no whole list model per change (with 664
/// rows under a busy Mac each frame rebuilt both, 23% of the main thread at rest; perf loop,
/// 2026-12-04).
@MainActor
@Suite(.serialized) struct WorkspacesMacOrderPatchTests {
    private func settle() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.03))
    }

    @Test func aBusyRowInTheMacsOrderIsPatchedNotRebuilt() throws {
        let store = AppStore.mock()
        // The Mac Studio's rows in its sidebar order, three of them in an open group (the mock's
        // `CMUX_MOBILE_MOCK_GROUPS` layout), the rest of its rows loose after them.
        let group = MacWorkspaceGroup(id: "grp_ship", name: "Ship", color: "green", index: 0)
        var place = 0
        store.workspaces = store.workspaces.map { row in
            guard row.macID == "mac-studio" else { return row }
            var row = row
            row.sidebarIndex = place
            place += 1
            if ["ws-web", "ws-ios", "ws-infra"].contains(row.id) { row.group = group }
            row.isPinned = false
            row.needsAttention = false
            return row
        }
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let page = NavigationStack { WorkspacesList(store: store, creator: creator, open: { _ in }) }
        let host = UIHostingController(rootView: page)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = host
        window.makeKeyAndVisible()
        let probe = ListApplyProbe.shared
        probe.counting = true
        defer {
            window.isHidden = true
            probe.counting = false
            _ = probe.takeCounts()
        }
        for _ in 0..<5 { settle() }
        _ = probe.takeCounts()
        // cmux.com, in the open Ship group.
        let busy = try #require(store.workspace(id: "ws-web"))
        #expect(busy.sidebarIndex != nil && busy.group != nil && !busy.isPinned && !busy.needsAttention)
        for round in 0..<10 {
            var row = try #require(store.workspace(id: busy.id))
            row.title = "codex: refactor the dialer \(round)"
            row.lastActivityAt = Date().addingTimeInterval(Double(round))
            store.updateWorkspaces(macID: row.macID, rows: [row])
            settle()
        }
        let counts = probe.takeCounts()
        #expect((counts["ws.inbox.patch"] ?? 0) >= 10, "the inbox did not follow the changes: \(counts)")
        #expect((counts["ws.inbox.whole"] ?? 0) == 0, "a row that kept its place built the whole inbox: \(counts)")
        #expect((counts["ws.model.patch"] ?? 0) >= 1, "the list model was not patched: \(counts)")
        #expect((counts["ws.model.whole"] ?? 0) == 0, "a row that kept its place built the whole list model: \(counts)")

        // A move in the Mac's order (the row goes to the end of its sidebar) still builds whole.
        var moved = try #require(store.workspace(id: busy.id))
        moved.sidebarIndex = 99
        store.updateWorkspaces(macID: moved.macID, rows: [moved])
        settle()
        let after = probe.takeCounts()
        #expect((after["ws.inbox.whole"] ?? 0) >= 1, "a move in the Mac's order was patched: \(after)")
        #expect((after["ws.model.whole"] ?? 0) >= 1, "a move in the Mac's order was patched: \(after)")
    }
}
#endif
