#if os(iOS) && DEBUG
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The list bench's animation check compares ticks with the list animating on screen. The old list counts a Core
/// Animation animation on a visible cell; the Metal list counted `engine.hasMotion`, which holds motion for rows below
/// the screen too. At n500 the bench's insert-remove adds its rows below the screen: both recordings held still at
/// 68255119, and Metal read 302 animating ticks against old's 0, so the check refused the pair.
@MainActor
@Suite(.serialized) struct WorkspacesMetalBenchAnimatingTests {
    private func mounted() -> (UIWindow, WorkspacesMetalController, WorkspacesCollectionActions) {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return (window, controller, actions)
    }

    /// `ids` as one section of loose rows.
    private func model(_ ids: [String], version: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        model.sections = [ListSectionIDs(id: "recent", items: ids.map { WorkspacesListModel.rowID($0) })]
        for id in ids { model.items[WorkspacesListModel.rowID(id)] = WorkspacesMetalDragTests.row(id) }
        model.version = version
        return model
    }

    /// Draws `count` frames a refresh apart on the engine's own clock (no sleep: the main actor is never let go, so a
    /// loaded host cannot move the display link or the clock between ticks); per tick, whether the engine had motion
    /// and whether the surface counted it.
    private func ticks(_ list: MetalListView, _ surface: WorkspacesMetalBenchSurface, _ count: Int) -> (motion: Int, counted: Int) {
        var motion = 0, counted = 0
        for _ in 0..<count {
            list.engine.advance(to: max(list.engine.now, CACurrentMediaTime()) + 1.0 / 60)
            list.setNeedsRedraw()
            _ = list.drawWithCommit()
            if list.engine.hasMotion { motion += 1 }
            if surface.benchIsAnimating() { counted += 1 }
        }
        return (motion, counted)
    }

    @Test func motionBelowTheScreenIsNotCountedAndMotionOnItIs() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        var ids = (0..<40).map { "r\($0)" }
        controller.update(model: model(ids, version: 1), actions: actions, animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        _ = list.drawWithCommit()
        let surface = try #require(ListBenchSurfaces.surface("workspaces", renderer: "metal") as? WorkspacesMetalBenchSurface)
        #expect(surface.mountedController === controller)
        _ = surface.benchIsAnimating()
        let shown = Set(list.engine.lastFrame.rows.map(\.id))
        // The last row drawn (it reaches past the screen's bottom): rows that come after it are off screen but inside
        // the engine's overscan, where it animates them, as the bench's insert-remove at n500 (its rows come at the top
        // of the loose section, just below Needs You and Pinned).
        let lastShown = try #require(list.engine.lastFrame.rows.filter { $0.index != nil }.max { $0.origin.y < $1.origin.y })
        let after = try #require(ids.firstIndex { WorkspacesListModel.rowID($0) == lastShown.id }) + 1
        #expect(after < ids.count - 2, "rows follow the last row drawn")

        // Rows come below the screen: they and the rows under them move, off screen.
        ids.insert(contentsOf: ["new0", "new1"], at: after)
        controller.update(model: model(ids, version: 2), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        let below = ticks(list, surface, 20)
        #expect(Set(list.engine.lastFrame.rows.map(\.id)) == shown, "the rows on screen are the same")
        #expect(below.motion > 0, "the engine animates the rows below the screen (the bench's 302 ticks at n500)")
        #expect(below.counted == 0, "no row on screen moved: \(below.motion) ticks of motion below the screen counted \(below.counted)")

        // A row comes at the top: the rows on screen slide down.
        _ = ticks(list, surface, 60)
        ids.insert("top", at: 0)
        controller.update(model: model(ids, version: 3), actions: actions, animated: true, membershipKey: 0)
        controller.applyPending()
        let above = ticks(list, surface, 20)
        #expect(above.counted > 0, "the rows on screen moved")
        #expect(above.counted <= above.motion)
    }
}
#endif
