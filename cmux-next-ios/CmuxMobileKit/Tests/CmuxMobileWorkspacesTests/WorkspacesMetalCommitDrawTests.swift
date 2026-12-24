#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
@testable import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list's first rows reach the screen in the same update as the drawer above them, as a UICollectionView's
/// cells do. The display link drew them one or two refreshes later: the open clip at 999fcb25 showed two frames of the
/// search drawer over no rows where the UIKit list showed one, over its rows. The rows are drawn now, presented with
/// the turn's commit (`MetalListView.drawWithCommit`), with no turn of the run loop and no tick.
@MainActor
@Suite(.serialized) struct WorkspacesMetalCommitDrawTests {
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

    @Test func theFirstRowsAreDrawnWithTheCommitThatBringsThem() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try #require(controller.list)
        let before = list.surface.frameSerial
        controller.update(model: WorkspacesApplyPerFrameTests.model(50, version: 1), actions: actions,
                          animated: false, membershipKey: 0)
        // No run loop turn, no display tick: the frame with the rows is made, and goes with this turn's commit.
        #expect(list.surface.frameSerial > before)
        #expect(!list.engine.lastFrame.rows.isEmpty)
    }

    /// The first rows come after a model of loading placeholders (a Mac still linking), as at every open: they are
    /// drawn with their commit too. The n5000 open at f56475fc scheduled them for the turn's end and drew them four
    /// refreshes later, so the drawer showed over no rows for 66 ms where the UIKit list showed it over its rows.
    @Test func theFirstRowsAfterPlaceholdersAreDrawnWithTheirCommit() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let list = try #require(controller.list)
        var loading = WorkspacesListModel()
        loading.sections = [ListSectionIDs(id: "loading", items: ["loading.0", "loading.1"])]
        loading.items["loading.0"] = .loading
        loading.items["loading.1"] = .loading
        loading.version = 1
        controller.update(model: loading, actions: actions, animated: false, membershipKey: 0)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        #expect(!controller.showedRows)
        let before = list.surface.frameSerial
        controller.update(model: WorkspacesApplyPerFrameTests.model(50, version: 2), actions: actions,
                          animated: false, membershipKey: 0)
        #expect(controller.showedRows)
        #expect(list.surface.frameSerial > before, "the rows' frame is made in the update's own turn")
        #expect(list.engine.lastFrame.rows.contains { $0.id == WorkspacesListModel.rowID("w0") })
    }

    /// A SwiftUI host gives the list its rows before the list joins the window (a screen being pushed): the list's
    /// first layout draws them, in the commit that shows the screen, with no display tick. The open clip at 08fbbd85
    /// showed the new screen's drawer over no rows for three refreshes where the UIKit list showed its rows at once.
    @Test func rowsGivenBeforeTheListIsOnScreenAreDrawnByItsFirstLayout() throws {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) }, menu: { _, _ in nil }, swipe: { _, _ in nil }, refresh: nil)
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let list = try #require(controller.list)
        controller.update(model: WorkspacesApplyPerFrameTests.model(50, version: 1), actions: actions,
                          animated: false, membershipKey: 0)
        #expect(list.window == nil)
        #expect(list.drawsWithLayout, "off screen, the rows wait for the list's first layout")
        let before = list.surface.frameSerial
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        window.rootViewController = screen
        window.makeKeyAndVisible()
        // The layout pass of the commit that shows the list, and no turn of the run loop: the rows' frame is made.
        window.layoutIfNeeded()
        #expect(!list.drawsWithLayout)
        #expect(list.surface.frameSerial > before, "the first layout draws the rows")
        let frame = list.engine.lastFrame
        #expect(frame.rows.contains { $0.id == WorkspacesListModel.rowID("w0") },
                """
                rows \(frame.rows.prefix(4).map { "\($0.id)@\($0.origin.y)" }) blank \(frame.blankRows) \
                offset \(frame.offset) engine \(list.engine.offset) insetTop \(list.engine.contentInsetTop) \
                scroll \(list.scrollView.contentOffset.y) adjusted \(list.scrollView.adjustedContentInset.top) \
                viewport \(frame.viewportSize) items \(list.engine.items.count)
                """)
    }

    /// UIKit can move the scroll view's insets before it tells the list (the drawer's collapse, then the settle): the
    /// frame drawn with the commit is at the scroll view's insets and offset, not the engine's stale ones.
    @Test func theCommitsFrameTakesTheScrollViewsInsetsFirst() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: WorkspacesApplyPerFrameTests.model(50, version: 1), actions: actions,
                          animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        let top = Double(list.scrollView.adjustedContentInset.top)
        list.engine.contentInsetTop = top + 54
        list.setNeedsRedraw()
        #expect(list.drawWithCommit())
        #expect(abs(list.engine.contentInsetTop - top) < 0.5, "engine top \(list.engine.contentInsetTop), UIKit's \(top)")
        #expect(abs(list.engine.lastFrame.offset - (Double(list.scrollView.contentOffset.y) + top)) < 0.5)
    }

    /// A scroll step draws its frame in its own turn, with its commit, where the hosted views are placed: a fling's
    /// spinners and live text never show a frame's scroll from their rows (the n5000 fling at 999fcb25: 27 frames).
    @Test func aScrollStepDrawsItsFrameInItsOwnTurn() throws {
        let (window, controller, actions) = mounted()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        controller.update(model: WorkspacesApplyPerFrameTests.model(200, version: 1), actions: actions,
                          animated: false, membershipKey: 0)
        let list = try #require(controller.list)
        #expect(list.drawsOnScroll)
        #expect(list.surface.presentsWithTransaction)
        for step in 1...5 {
            let before = list.surface.frameSerial
            list.scrollView.contentOffset.y += 97
            // No tick and no turn of the run loop: the step's frame is made, at the scroll view's offset.
            #expect(list.surface.frameSerial == before + 1, "step \(step)")
            let top = Double(list.scrollView.adjustedContentInset.top)
            #expect(abs(list.engine.lastFrame.offset - (Double(list.scrollView.contentOffset.y) + top)) < 0.5)
        }
    }

    @Test func presentCountersSayWhatReachedTheScreen() {
        // Five frames made, four shown; the last shown 50 ms after the one before.
        let taken = ListPresentLog.Taken(
            presents: [0, 1.0 / 60, 2.0 / 60, 2.0 / 60 + 0.05].enumerated().map { index, time in
                ListPresentLog.Present(serial: index == 3 ? 5 : index + 1, time: time, reported: false)
            },
            gpuMs: [1, 2, 3, 4]
        )
        let counters = WorkspacesMetalPresentCounters.counters(taken, framesMade: 5)
        #expect(counters["present.frames"] == 4)
        #expect(counters["present.unshown"] == 1)
        #expect(counters["present.reported"] == 0)
        #expect(counters["present.max"] == 50)
        #expect(counters["present.p95"] == 50)
        #expect(counters["present.gpuP95"] == 4)
        let none = WorkspacesMetalPresentCounters.counters(ListPresentLog.Taken(), framesMade: 0)
        #expect(none["present.frames"] == 0 && none["present.max"] == 0)
    }
}
#endif
