#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list drew a working row's dots and shimmer itself, so its frame loop ran on every display tick while one
/// showed (the list bench's open, 2026-12-22: main-thread CPU 0.22 ms a tick at the median against the old list's
/// 0.08, whose spinners and shimmers turn in Core Animation). The row now leaves them to the old row's own views
/// (`CmuxSpinnerView`, `ShimmerHighlightView`), placed over the drawing, and nothing in the frame keeps the loop
/// running.
@MainActor
@Suite(.serialized) struct WorkspacesMetalAnimationsTests {
    private func model(working: Bool, version: Int) -> WorkspacesListModel {
        var model = WorkspacesApplyPerFrameTests.model(6, version: version)
        let id = WorkspacesListModel.rowID("w0")
        if working, case var .row(row)? = model.items[id] {
            row.status = .working
            model.items[id] = .row(row)
        }
        return model
    }

    @Test func aWorkingRowsSpinnerTurnsOverTheListAndTheListRests() throws {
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
        defer { window.isHidden = true }
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        let list = try #require(controller.list)
        let id = WorkspacesListModel.rowID("w0")

        controller.update(model: model(working: true, version: 1), actions: actions, animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        let font = controller.presenter.type(list.engine.appearance.contentSizeCategory).subheadline
        let frame = list.engine.frame(at: list.engine.now)
        controller.animations.place(frame, lineFont: font)
        let drawn = try #require(frame.rows.first { $0.id == id })
        let mark = try #require(WorkspacesMetalAnimations.mark(in: drawn.display))
        let spinner = try #require(controller.animations.shownSpinners[id])
        // At the row's mark, the old row's 10 points.
        #expect(abs(spinner.midX - (drawn.origin.x + mark.midX)) < 0.01)
        #expect(abs(spinner.midY - (drawn.origin.y + mark.midY)) < 0.01)
        #expect(spinner.width == WorkspacesMetalAnimations.side)
        #expect(controller.animations.shownSpinners.count == 1)
        // The shimmer over line 2, one line of the line's font tall.
        let line = try #require(drawn.display.textFrames[WorkspacesMetalPresenter.shimmerName])
        let shimmer = try #require(controller.animations.shownShimmers[id])
        #expect(abs(shimmer.minY - (drawn.origin.y + line.minY)) < 0.01)
        #expect(abs(shimmer.height - font.lineHeight) < 0.5)
        #expect(controller.animations.shownShimmers.count == 1)
        // Nothing timed left in the drawing: the list's frame loop rests.
        let hasSpinner = frame.hasSpinner
        #expect(hasSpinner == false)
        #expect(controller.animations.overlay.superview === list)

        // Done working: the spinner goes.
        controller.update(model: model(working: false, version: 2), actions: actions, animated: false, membershipKey: 0)
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        controller.animations.place(list.engine.frame(at: list.engine.now), lineFont: font)
        #expect(controller.animations.shownSpinners.isEmpty)
        #expect(controller.animations.shownShimmers.isEmpty)
    }
}
#endif
