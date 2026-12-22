#if os(iOS)
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list converts the rows near the screen and holds the rest `pending` (a height estimate, nothing drawn):
/// converting all 4527 rows of the n5000 bench at the mount cost 51 ms, where the UICollectionView list builds a
/// 100-row page. A pending row converts when a scroll, a jump or an apply brings it near, before it is drawn.
@MainActor
@Suite(.serialized) struct WorkspacesMetalNearRowsTests {
    private struct Host {
        let window: UIWindow
        let controller: WorkspacesMetalController
    }

    private func mount(_ count: Int) -> Host {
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
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: WorkspacesApplyPerFrameTests.model(count, version: 1), actions: actions,
                          animated: false, membershipKey: 0)
        turn()
        return Host(window: window, controller: controller)
    }

    private func turn() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    private static func isPending(_ row: ListRow) -> Bool {
        guard case .pending = row.content(as: WorkspacesMetalContent.self)?.body else { return false }
        return true
    }

    /// The pending rows among those on screen and a screen past either edge (what the engine draws).
    private func pendingNearScreen(_ host: Host) throws -> [String] {
        let engine = try #require(host.controller.list?.engine)
        let screen = engine.viewportHeight
        let items = engine.items
        return engine.indices(above: screen, below: screen).filter { $0 < items.count }
            .map { items[$0].row }.filter(Self.isPending).map(\.id)
    }

    @Test func aLongListConvertsOnlyTheRowsNearTheScreen() throws {
        let host = mount(5000)
        defer { host.window.isHidden = true }
        let converted = host.controller.snapshots.rowsConverted
        #expect(converted < 200, "rows converted at the mount: \(converted)")
        #expect(converted + host.controller.snapshots.pending.count == 5000, "a row is converted once or held pending")
        #expect(try pendingNearScreen(host).isEmpty)
        let engine = try #require(host.controller.list?.engine)
        #expect(engine.items.count >= 5000, "every row has a place and a height in the index")
    }

    @Test func rowsComingNearConvertBeforeTheyAreDrawn() throws {
        let host = mount(5000)
        defer { host.window.isHidden = true }
        let engine = try #require(host.controller.list?.engine)
        // A drag or a fling to the middle.
        engine.setOffset(engine.contentHeight / 2)
        host.controller.realizeNearRows()
        #expect(try pendingNearScreen(host).isEmpty, "pending rows near the middle")
        // A jump to the last row (search, the scroll-to-top button's opposite).
        let last = try #require(engine.items.last?.row.id)
        #expect(engine.scrollToRow(last, position: .bottom, animated: false))
        host.controller.realizeNearRows()
        turn()
        #expect(try pendingNearScreen(host).isEmpty, "pending rows at the end")
        let lastRow = try #require(engine.items.last?.row)
        #expect(!Self.isPending(lastRow))
    }

    @Test func aShortListHasNoPendingRows() {
        let host = mount(50)
        defer { host.window.isHidden = true }
        #expect(host.controller.snapshots.pending.isEmpty)
        #expect(host.controller.snapshots.pendingMade == 0)
    }
}
#endif
