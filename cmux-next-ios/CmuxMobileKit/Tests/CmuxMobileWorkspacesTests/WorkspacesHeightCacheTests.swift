#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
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

    /// A cell names its own text size: its traits change with the person's text size before the
    /// list applies its next model, so a cell measured then files its height under the new size.
    @Test func aCellsOwnTextSizeChoosesItsHeights() {
        let cache = WorkspacesHeightCache()
        let row = WorkspacesHeightCache.Key(id: "ws.w1", item: Self.item("w1"))
        cache.textSize = .large
        cache.store(row, width: 390, height: 140, size: .accessibilityLarge)
        #expect(cache.height(row, width: 390) == nil, "a height measured at the accessibility size was filed under the list's")
        #expect(cache.height(row, width: 390, size: .accessibilityLarge) == 140)
    }

    /// Rows the list no longer has leave the cache at every text size; the others stay.
    @Test func closedWorkspacesLeaveTheCacheAtEverySize() {
        let cache = WorkspacesHeightCache()
        let kept = WorkspacesHeightCache.Key(id: "ws.w1", item: Self.item("w1"))
        let closed = WorkspacesHeightCache.Key(id: "ws.w2", item: Self.item("w2"))
        for size in [UIContentSizeCategory.accessibilityLarge, .accessibilityExtraExtraLarge] {
            cache.store(kept, width: 390, height: 140, size: size)
            cache.store(closed, width: 390, height: 150, size: size)
        }
        cache.prune(keeping: ["ws.w1"])
        for size in [UIContentSizeCategory.accessibilityLarge, .accessibilityExtraExtraLarge] {
            #expect(cache.entryIDs(at: size) == ["ws.w1"], "\(size)")
            #expect(cache.height(closed, width: 390, size: size) == nil, "a closed workspace's height stayed at \(size)")
            #expect(cache.height(kept, width: 390, size: size) == 140)
        }
    }

    /// The list prunes when rows come or go: a closed workspace's measured height leaves with it.
    @Test func theListDropsTheHeightsOfRowsItNoLongerHas() throws {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let list = WorkspacesListController(control: WorkspacesListControl())
        let view = list.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        // An accessibility size: each row has a height of its own (not one per shape).
        window.traitOverrides.preferredContentSizeCategory = .accessibilityLarge
        window.rootViewController = screen
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        list.update(model: WorkspacesApplyPerFrameTests.model(20), actions: actions, animated: false, membershipKey: 0)
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        view.layoutIfNeeded()
        let size = UIContentSizeCategory.accessibilityLarge
        let closed = WorkspacesListModel.rowID("w0")
        #expect(list.heightCache.entryIDs(at: size).contains(closed), "the first row was not measured: \(list.heightCache.entryIDs(at: size))")
        var fewer = WorkspacesApplyPerFrameTests.model(20)
        fewer.sections[0].items.removeAll { $0 == closed }
        fewer.items[closed] = nil
        list.update(model: fewer, actions: actions, animated: false, membershipKey: 1)
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        view.layoutIfNeeded()
        #expect(!list.heightCache.entryIDs(at: size).contains(closed), "a closed workspace's height stayed")
        #expect(list.heightCache.entryIDs(at: size).contains(WorkspacesListModel.rowID("w1")), "a listed row's height went")
    }
}
#endif
