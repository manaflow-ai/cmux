#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list drags as the UIKit list does (`WorkspacesCollection+Drag.swift`): the rows hold still, the place is
/// the finger's among them, a line shows it, and the drop applies the order unanimated. The renderer's gap that parted
/// the rows put ws-web after the Docs header where the UIKit list put it after ws-infra
/// (WorkspacesMetalParityUITests.testDragWithinAGroup at e24ba45d).
@MainActor
@Suite(.serialized) struct WorkspacesMetalDropLineTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    private struct Host {
        let controller: WorkspacesMetalController
        let list: MetalListView
        let window: UIWindow
    }

    private func host() throws -> Host {
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        window.rootViewController = screen
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        window.makeKeyAndVisible()
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        var actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        actions.canDrag = { _, item in if case .row = item { true } else { false } }
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions,
                          metal: WorkspacesMetalActions(tap: { _, _ in }, pressBegan: { _, _ in }, accessibility: { _, _, _ in }),
                          animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        return Host(controller: controller, list: try #require(controller.list), window: window)
    }

    private func id(_ index: Int) -> String { WorkspacesListModel.rowID("w\(index)") }

    /// The UIKit list autoscrolled with the finger 6 pt above the composer's top (5965d27a's parity run); the
    /// Metal list's 44 pt bands at the viewport's edges, under the composer, never did.
    @Test func itsAutoscrollBandsSitInsideTheInsetsAsTheCollectionViews() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        let engine = host.list.engine
        #expect(engine.autoscrollBand == .collectionView)
        let bottom = CGFloat(engine.viewportHeight - engine.contentInsetBottom)
        #expect(ListDragMath.autoscrollVelocity(pointerY: bottom - 6, visibleTop: CGFloat(engine.contentInsetTop),
                                                visibleBottom: bottom, band: .collectionView) > 0)
    }

    @Test func rowsHoldStillAndALineShowsThePlace() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        let engine = host.list.engine
        #expect(engine.dragKeepsSlots)
        let w0 = try #require(host.controller.cellFrame(of: id(0)))
        let w1 = try #require(host.controller.cellFrame(of: id(1)))
        let w3 = try #require(host.controller.cellFrame(of: id(3)))
        let w4 = try #require(host.controller.cellFrame(of: id(4)))
        #expect(engine.beginDrag(rowID: id(0), at: CGPoint(x: w0.midX, y: w0.midY)))
        // Between w3's middle and w4's: after w3 (slot 3 of w1...w5).
        _ = engine.moveDrag(to: CGPoint(x: w0.midX, y: (w3.midY + w4.midY) / 2))
        turn()
        #expect(host.controller.rowDrag?.destination?.item == 3)
        #expect(host.controller.rowDrag?.moves == true)
        #expect(host.controller.cellFrame(of: id(1)) == w1, "no row moved up into the lifted row's slot")
        #expect(engine.drawnRows.first { $0.id == id(1) && !$0.isLifted }?.frame.minY == engine.slotFrame(engine.index(of: id(1))!)?.minY)
        // The lifted row's slot keeps the row at half opacity, as the UIKit list keeps its drag source's cell (the
        // parity run's video at 69ac7ef7: the Metal list left it empty).
        let source = engine.drawnRows.filter { $0.id == id(0) && !$0.isLifted }
        #expect(source.count == 1 && source.first?.opacity == 0.5)
        #expect(source.first?.frame.minY == engine.slotFrame(engine.index(of: id(0))!)?.minY)
        let line = try #require(host.controller.dropLineShown)
        #expect(abs(line.frame.midY - ((w3.maxY + w4.minY) / 2 + CGFloat(engine.offset))) < 0.01)
        #expect(line.frame.minX == 20 && line.frame.height == 3)
        // In the tint as the system's drag dims it: the label colour, as the UIKit list's line shows.
        #expect(line.fill == host.controller.presenter.palette(engine.appearance).label)

        engine.endDrag(drop: true)
        #expect(host.controller.shownItemIDs(inSection: "recent") == [1, 2, 3, 0, 4, 5].map(id))
        #expect(host.controller.dropLineShown == nil)
        // The order changes at once, as the UIKit list applies it: the next frame draws w1 in w0's old slot already
        // (an animated apply would still be sliding it up).
        let frame = engine.frame(at: engine.lastFrame.time + 0.016)
        let index = try #require(engine.index(of: id(1)))
        let slot = try #require(engine.slotFrame(index))
        #expect(frame.rows.first { $0.id == id(1) }?.origin.y == slot.minY)
    }

    /// The finger over the composer leaves the list, as a drop session leaves the UIKit list's collection view: the
    /// line and the place go, and letting go there puts the row back (669787e2's parity run: the Metal list kept the
    /// place and scrolled to the end).
    @Test func offTheListTheLineAndThePlaceGoAndTheRowGoesBack() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        let engine = host.list.engine
        let w0 = try #require(host.controller.cellFrame(of: id(0)))
        let w3 = try #require(host.controller.cellFrame(of: id(3)))
        let w4 = try #require(host.controller.cellFrame(of: id(4)))
        let before = host.controller.shownItemIDs(inSection: "recent")
        #expect(engine.beginDrag(rowID: id(0), at: CGPoint(x: w0.midX, y: w0.midY)))
        _ = engine.moveDrag(to: CGPoint(x: w0.midX, y: (w3.midY + w4.midY) / 2))
        turn()
        #expect(host.controller.dropLineShown != nil)
        engine.dragExited()
        #expect(host.controller.dropLineShown == nil, "no line off the list")
        #expect(host.controller.rowDrag?.gap == nil && host.controller.rowDrag?.moves == false)
        engine.endDrag(drop: true)
        #expect(host.controller.shownItemIDs(inSection: "recent") == before, "the row went back")
    }

    @Test func atItsOwnPlaceNoLineAndNoDrop() throws {
        let host = try host()
        defer { host.window.isHidden = true }
        let engine = host.list.engine
        let w2 = try #require(host.controller.cellFrame(of: id(2)))
        #expect(engine.beginDrag(rowID: id(2), at: CGPoint(x: w2.midX, y: w2.midY)))
        _ = engine.moveDrag(to: CGPoint(x: w2.midX, y: w2.midY + 3))
        turn()
        #expect(host.controller.rowDrag?.destination?.item == 2)
        #expect(host.controller.rowDrag?.moves == false)
        #expect(host.controller.dropLineShown == nil)
        engine.endDrag(drop: true)
        #expect(host.controller.shownItemIDs(inSection: "recent") == (0..<6).map(id))
        #expect(host.controller.dropLineShown == nil)
    }
}
#endif
