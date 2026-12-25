#if os(iOS)
@preconcurrency import CmuxMetalList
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

    /// A working row's menu preview carries its spinner and shimmer, as the UIKit list's live cell does (rename clip at
    /// 08fbbd85: the drawn Metal row lifted without them); Reduce Motion drops the shimmer, as the list does.
    @Test func aWorkingRowsMenuPreviewCarriesItsSpinnerAndShimmer() throws {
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
            content: { _, _ in AnyView(EmptyView()) }, menu: { _, _ in nil }, swipe: { _, _ in nil }, refresh: nil)
        let list = try #require(controller.list)
        controller.update(model: model(working: true, version: 1), actions: actions, animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        let frame = list.engine.frame(at: list.engine.now)
        let working = try #require(frame.rows.first { $0.id == WorkspacesListModel.rowID("w0") })
        let idle = try #require(frame.rows.first { $0.id == WorkspacesListModel.rowID("w1") })
        let overlays = try #require(list.previewOverlays)
        let views = overlays(working)
        let spinner = try #require(views.first { !($0 is ShimmerHighlightView) })
        let shimmer = try #require(views.first { $0 is ShimmerHighlightView })
        #expect(views.count == 2)
        #expect(spinner.frame == WorkspacesMetalAnimations.mark(in: working.display), "at the row's mark, in row points")
        #expect(shimmer.frame == working.display.textFrames[WorkspacesMetalPresenter.shimmerName])
        #expect(overlays(idle).isEmpty, "an idle row's preview is the drawn row alone")
        let font = controller.presenter.type(list.engine.appearance.contentSizeCategory).subheadline
        #expect(WorkspacesMetalAnimations.previewViews(for: working, lineFont: font, reducedMotion: true).count == 1)
    }

    /// A lifted row covers the spinners and shimmers of the rows under it, as the UIKit list's drag preview covers its
    /// cells': over the drawing, a working row's shimmer swept across the lifted row (into-group at 08fbbd85, 21 frames
    /// of text over text where the UIKit list had 5). Under the lifted row's shape only what shows through it shows.
    @Test func aLiftedRowCoversTheSpinnersAndShimmersUnderIt() throws {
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
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) }, menu: { _, _ in nil }, swipe: { _, _ in nil }, refresh: nil)
        // Rows lift only where the host lets them (8c24394a's run: no canDrag, no lift, the test failed there).
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        let list = try #require(controller.list)
        let working = WorkspacesListModel.rowID("w0"), lifted = WorkspacesListModel.rowID("w2")
        controller.update(model: model(working: true, version: 1), actions: actions, animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        let font = controller.presenter.type(list.engine.appearance.contentSizeCategory).subheadline
        let engine = list.engine
        let w0 = try #require(controller.cellFrame(of: working))
        let w2 = try #require(controller.cellFrame(of: lifted))
        controller.animations.place(engine.frame(at: engine.now), lineFont: font)
        #expect(controller.animations.overlay.layer.mask == nil, "nothing lifted, nothing covered")

        // The system draws the phone's lifted row: its preview stands above the list's views in the window and
        // covers them itself, so nothing is masked (8df3ff14 moved the lift to the system; this test then failed).
        #expect(engine.dragPreviewIsSystems)
        #expect(engine.beginDrag(rowID: lifted, at: CGPoint(x: w2.midX, y: w2.midY), alreadyLifted: true))
        _ = engine.moveDrag(to: CGPoint(x: w2.midX, y: w0.midY))
        let systems = engine.frame(at: engine.now + 1)
        controller.animations.place(systems, lineFont: font)
        #expect(WorkspacesMetalAnimations.liftedShape(systems) == nil, "no lifted row of the engine's")
        #expect(controller.animations.overlay.layer.mask == nil, "the system's preview covers the views itself")
        engine.endDrag(drop: false)
        controller.animations.place(engine.frame(at: engine.now + 1), lineFont: font)

        // A lifted row the engine draws (a lift the system does not draw) covers them as the drag preview would.
        engine.dragPreviewIsSystems = false
        #expect(engine.beginDrag(rowID: lifted, at: CGPoint(x: w2.midX, y: w2.midY)))
        _ = engine.moveDrag(to: CGPoint(x: w2.midX, y: w0.midY))
        let frame = engine.frame(at: engine.now + 1)
        controller.animations.place(frame, lineFont: font)
        let shape = try #require(WorkspacesMetalAnimations.liftedShape(frame))
        let row = try #require(frame.rows.first { $0.isLifted })
        let spinner = try #require(controller.animations.shownSpinners[working])
        let shimmer = try #require(controller.animations.shownShimmers[working])
        #expect(shape.rect.intersects(spinner) && shape.rect.intersects(shimmer), "\(shape.rect) \(spinner) \(shimmer)")
        #expect(abs(shape.radius - WorkspacesMetalPresenter.liftCorner * row.scale) < 0.001)
        let animations = controller.animations
        #expect(animations.overlay.layer.mask === animations.liftMask)
        let layers = (animations.liftMask.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
        #expect(layers.count == 2)
        // Around the lifted row the views show whole; under it, as much as shows through the lifted row.
        let around = try #require(layers.first { $0.fillRule == .evenOdd })
        let under = try #require(layers.first { $0.fillRule != .evenOdd })
        #expect(around.path?.contains(CGPoint(x: shape.rect.midX, y: shape.rect.midY), using: .evenOdd) == false)
        #expect(around.path?.contains(CGPoint(x: 4, y: shape.rect.maxY + 40), using: .evenOdd) == true)
        let box = try #require(under.path?.boundingBox)
        #expect(abs(box.minY - shape.rect.minY) < 0.01 && abs(box.height - shape.rect.height) < 0.01)
        #expect(abs(CGFloat(under.opacity) - (1 - row.opacity)) < 0.001)

        engine.endDrag(drop: false)
        controller.animations.place(engine.frame(at: engine.now + 2), lineFont: font)
        #expect(controller.animations.overlay.layer.mask == nil, "the drop uncovers them")
        engine.dragPreviewIsSystems = true
    }
}
#endif
