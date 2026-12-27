#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A change's motion begins at the display time of the first frame that draws it, as Core Animation begins an animation
/// at its commit. The UIKit list's unfold (fold clip, 711f396f) drew the header without its count and the rows still,
/// then the rows at 0.05, 0.15, 0.29 of the way; the Metal list's first frame was already 0.02 in, then 0.11, 0.24: a
/// frame ahead, without the UIKit list's still frame.
@MainActor
@Suite(.serialized) struct WorkspacesMetalFirstFrameTests {
    @Test func theFirstFrameIsTheNextRefreshOnTheLinksGrid() throws {
        let refresh = 1.0 / 60
        // A tick drew at 10.0 (its frame shows then); the next fires at 10.0 and shows a refresh on.
        let early = try #require(MetalListView.firstFrameTime(now: 9.99, lastShown: 10, refresh: refresh, ticking: false))
        #expect(abs(early - (10 + refresh)) < 1e-9)
        let later = try #require(MetalListView.firstFrameTime(now: 10.005, lastShown: 10, refresh: refresh, ticking: false))
        #expect(abs(later - (10 + 2 * refresh)) < 1e-9)
        // Idle for a while: the grid holds.
        let idle = try #require(MetalListView.firstFrameTime(now: 12.5001, lastShown: 10, refresh: refresh, ticking: false))
        #expect(abs(idle - (10 + 151 * refresh)) < 1e-6)
        // In a tick, this tick's frame.
        #expect(MetalListView.firstFrameTime(now: 9.99, lastShown: 10, refresh: refresh, ticking: true) == 10)
        // Before any tick: none.
        #expect(MetalListView.firstFrameTime(now: 1, lastShown: 0, refresh: refresh, ticking: false) == nil)
    }

    @Test func anAnimatedMoveIsStillAtItsStartUntilItsFirstFrameShows() throws {
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        window.rootViewController = screen
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        controller.applyPending()
        let list = try #require(controller.list)
        // The display link draws a frame (the simulator's 60 Hz refresh read from its tick): the grid is known.
        for _ in 0..<50 where list.refreshInterval < 0.0125 {
            list.setNeedsRedraw()
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        try #require(list.refreshInterval > 0.0125, "the link ticked")
        let id = WorkspacesListModel.rowID("w5")
        let before = try #require(list.engine.lastFrame.rows.first { $0.id == id && $0.index != nil }).frame.minY

        var moved = WorkspacesApplyPerFrameTests.model(6, version: 2)
        moved.sections[0].items.removeAll { $0 == id }
        moved.sections[0].items.insert(id, at: 0)
        let applied = CACurrentMediaTime()
        controller.update(model: moved, actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        // The next frame shows at least a refresh on: half a refresh after the apply the row has not left its place.
        // Begun at the apply, a 0.3 s spring had moved it 1 percent of its 5 rows by then (about 4 pt).
        let soon = list.engine.frame(at: applied + list.refreshInterval * 0.45)
        let row = try #require(soon.rows.first { $0.id == id && $0.index != nil })
        #expect(abs(row.frame.minY - before) < 0.25, "at its start: \(row.frame.minY) against \(before)")
        // And it moves from then on.
        let later = list.engine.frame(at: applied + 0.15)
        let rowLater = try #require(later.rows.first { $0.id == id && $0.index != nil })
        #expect(rowLater.frame.minY < before - 20, "under way")
    }
}
#endif
