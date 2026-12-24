#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// A gap the Mac's rules refuse shows no line and takes no drop, as the UIKit list's (#87103 at c1275f71: "Couldn't
/// move" after a drop over a pinned group's header). The rules are asked once per gap, not once per frame.
@MainActor
@Suite(.serialized) struct WorkspacesMetalDropRefusalTests {
    private final class Asked {
        var gaps: [WorkspaceDropGap] = []
        var drops = 0
    }

    private struct Host {
        let controller: WorkspacesMetalController
        let list: MetalListView
        let window: UIWindow
    }

    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    private func host(refuses: Bool, asked: Asked) throws -> Host {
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
        actions.refusesDrop = { _, gap in
            asked.gaps.append(gap)
            return refuses
        }
        actions.drop = { _, _, answered in
            asked.drops += 1
            answered(true)
        }
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions,
                          metal: WorkspacesMetalActions(tap: { _, _ in }, pressBegan: { _, _ in }, accessibility: { _, _, _ in }),
                          animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        return Host(controller: controller, list: try #require(controller.list), window: window)
    }

    private func id(_ index: Int) -> String { WorkspacesListModel.rowID("w\(index)") }

    @Test func aGapTheMacRefusesShowsNoLineAndTakesNoDrop() throws {
        let asked = Asked()
        let host = try host(refuses: true, asked: asked)
        defer { host.window.isHidden = true }
        let engine = host.list.engine
        let w0 = try #require(host.controller.cellFrame(of: id(0)))
        let w3 = try #require(host.controller.cellFrame(of: id(3)))
        let w4 = try #require(host.controller.cellFrame(of: id(4)))
        #expect(engine.beginDrag(rowID: id(0), at: CGPoint(x: w0.midX, y: w0.midY)))
        let between = (w3.midY + w4.midY) / 2
        // The finger moves within one gap over several frames: the rules are asked once.
        for dy in [-2.0, 0, 2] {
            _ = engine.moveDrag(to: CGPoint(x: w0.midX, y: between + dy))
            turn()
        }
        #expect(asked.gaps.count == 1, "asked \(asked.gaps.count) times for one gap")
        #expect(host.controller.rowDrag?.gap == nil)
        #expect(host.controller.rowDrag?.moves == false)
        #expect(host.controller.dropLineShown == nil, "no line where the Mac does not take the row")
        engine.endDrag(drop: true)
        turn()
        #expect(asked.drops == 0, "letting go there sends nothing")
        #expect(host.controller.shownItemIDs(inSection: "recent") == (0..<6).map(id), "the row goes back")
    }

    @Test func aGapTheMacTakesShowsItsLine() throws {
        let asked = Asked()
        let host = try host(refuses: false, asked: asked)
        defer { host.window.isHidden = true }
        let engine = host.list.engine
        let w0 = try #require(host.controller.cellFrame(of: id(0)))
        let w3 = try #require(host.controller.cellFrame(of: id(3)))
        let w4 = try #require(host.controller.cellFrame(of: id(4)))
        #expect(engine.beginDrag(rowID: id(0), at: CGPoint(x: w0.midX, y: w0.midY)))
        _ = engine.moveDrag(to: CGPoint(x: w0.midX, y: (w3.midY + w4.midY) / 2))
        turn()
        #expect(asked.gaps.count == 1)
        #expect(host.controller.rowDrag?.gap != nil)
        #expect(host.controller.dropLineShown != nil)
        engine.endDrag(drop: true)
        // Not in the drop's turn: the data path's work would freeze the row's settle (f12c7d8f's out-of-group clip,
        // 165 ms without a frame). Sent once the row has settled.
        #expect(asked.drops == 0, "not sent under the settle")
        let deadline = Date().addingTimeInterval(2)
        while asked.drops == 0, Date() < deadline { turn() }
        #expect(asked.drops == 1, "sent after the settle")
        withExtendedLifetime(host) {}
    }

    /// The list closed (its controller gone) between the drop and the send: the drop is still sent.
    @Test func aDropIsSentWhenTheListClosesBeforeTheSend() throws {
        let asked = Asked()
        var held: Host? = try host(refuses: false, asked: asked)
        weak var controller = held?.controller
        do {
            let host = try #require(held)
            let engine = host.list.engine
            let w0 = try #require(host.controller.cellFrame(of: id(0)))
            let w3 = try #require(host.controller.cellFrame(of: id(3)))
            let w4 = try #require(host.controller.cellFrame(of: id(4)))
            #expect(engine.beginDrag(rowID: id(0), at: CGPoint(x: w0.midX, y: w0.midY)))
            _ = engine.moveDrag(to: CGPoint(x: w0.midX, y: (w3.midY + w4.midY) / 2))
            turn()
            engine.endDrag(drop: true)
            #expect(asked.drops == 0)
            host.window.isHidden = true
            host.window.rootViewController = nil
        }
        held = nil
        let deadline = Date().addingTimeInterval(2)
        while asked.drops == 0, Date() < deadline { turn() }
        #expect(asked.drops == 1, "the closed list's drop was sent")
        _ = controller
    }
}
#endif
