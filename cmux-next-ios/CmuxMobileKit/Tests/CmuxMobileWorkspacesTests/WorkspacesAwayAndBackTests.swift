#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Workspaces row being read is where it was when the person comes back to the list: after a
/// tab switch, or after opening a workspace and going back, while the Mac added, closed and moved
/// rows above it. Out of the window (another tab is shown, or a workspace is pushed over the list)
/// the list still applies every change, but it kept the row being read in place only while it was
/// in a window, so each row that came above it while away pushed the list down by a row: the
/// improve loop's tour on 44c957c0 (17 Pro, 500 busy agents) saw the row being read move 61.3 pt
/// with no finger down after an open-and-back and a tab round trip (ILWATCH shifted=3 above=7).
/// Aziz's rule: "The viewport never moves because a row changed outside it."
@MainActor
@Suite(.serialized) struct WorkspacesAwayAndBackTests {
    struct Host {
        let window: UIWindow
        let screen: UIViewController
        let list: WorkspacesListController
        let view: WorkspacesCollectionView
        let actions: WorkspacesCollectionActions
    }

    enum Change: String, CustomStringConvertible, CaseIterable {
        /// New workspaces arrive at the top of the list (a busy Mac starting agents).
        case arrivals
        /// Workspaces come, go and move among the rows above the one being read (two come for each
        /// one that goes, so the rows above it grow).
        case churn
        var description: String { rawValue }
    }

    static let now = Date(timeIntervalSince1970: 2_000_000_000)
    static let count = 545

    static func row(_ id: String) -> WorkspacesListItem {
        let ws = Workspace(id: id, macID: "mac-1", title: "agent \(id)", directory: "", branch: nil, tabs: [], lastActivityAt: now)
        return .row(WorkspaceRowModel(workspace: ws, status: .idle, isStale: false, tracksMacData: false,
                                      canManage: true, canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    static func model(_ ids: [String], version: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        model.sections = [ListSectionIDs(id: "recent", items: ids.map(WorkspacesListModel.rowID))]
        for id in ids { model.items[WorkspacesListModel.rowID(id)] = row(id) }
        model.version = version
        return model
    }

    private func host() -> Host {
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
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return Host(window: window, screen: screen, list: list, view: view, actions: actions)
    }

    /// Lets the main run loop turn (the list applies at the end of the turn its updates came in).
    private func turn(_ seconds: TimeInterval = 0.02) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    /// Where row `id` starts below the list's offset (its place on screen), from the layout.
    private func top(_ host: Host, _ id: String) -> CGFloat? {
        guard let item = host.list.shownItemIDs(inSection: "recent").firstIndex(of: WorkspacesListModel.rowID(id)),
              let frame = host.view.layoutAttributesForItem(at: IndexPath(item: item, section: 0))?.frame else { return nil }
        return frame.minY - host.view.contentOffset.y
    }

    @Test(arguments: Change.allCases)
    func theRowBeingReadIsWhereItWasWhenThePersonComesBack(_ change: Change) throws {
        let host = host()
        defer { host.window.isHidden = true }
        var ids = (0..<Self.count).map { "w\($0)" }
        host.list.update(model: Self.model(ids, version: 1), actions: host.actions, animated: false, membershipKey: 0)
        turn()
        // Row w300 120 pt under the list's top, every row above it laid out on the way down.
        let index = try #require(ids.firstIndex(of: "w300"))
        var offset: CGFloat = 0
        for _ in 0..<200 {
            host.view.layoutIfNeeded()
            let frame = try #require(host.view.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame)
            let wanted = frame.minY - 120 - host.view.adjustedContentInset.top
            if abs(offset - wanted) <= 0.25 { break }
            offset = offset < wanted ? min(wanted, offset + host.view.bounds.height / 2) : wanted
            host.view.contentOffset.y = offset
            turn()
        }
        let before = try #require(top(host, "w300"))
        // Away: another tab is shown, or a workspace is pushed over the list. Both take the list's
        // view out of the window; the list keeps applying what the Mac sends.
        host.view.removeFromSuperview()
        #expect(host.view.window == nil)
        var version = 1
        var rng = AwayRandom(seed: 0x40)
        for step in 0..<6 {
            switch change {
            case .arrivals:
                ids.insert("new\(step)", at: 0)
            case .churn:
                // Well above the screen: the rows on screen (and the one peeking above w300) stay put.
                let limit = UInt64(try #require(ids.firstIndex(of: "w300")) - 20)
                ids.insert("new\(step)", at: Int(rng.next() % limit))
                ids.insert("more\(step)", at: Int(rng.next() % limit))
                ids.remove(at: Int(rng.next() % (limit - 1)))
                let from = Int(rng.next() % (limit - 1)), to = Int(rng.next() % (limit - 1))
                ids.insert(ids.remove(at: from), at: to)
            }
            version += 1
            host.list.update(model: Self.model(ids, version: version), actions: host.actions, animated: true, membershipKey: version)
            turn(0.05)
        }
        // Back: the list's view is in the window again, at the size it left with.
        host.view.frame = host.screen.view.bounds
        host.screen.view.addSubview(host.view)
        turn()
        host.view.layoutIfNeeded()
        let after = try #require(top(host, "w300"), "the row being read is not listed")
        #expect(abs(after - before) <= 0.5,
                "the row being read moved \(after - before) pt while the list was away (\(change))")
        #expect(host.list.shownItemIDs(inSection: "recent") == ids.map(WorkspacesListModel.rowID), "the list shows an older order")
    }
}

/// A seeded generator (SplitMix64): every run plays the same changes.
private struct AwayRandom: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
#endif
