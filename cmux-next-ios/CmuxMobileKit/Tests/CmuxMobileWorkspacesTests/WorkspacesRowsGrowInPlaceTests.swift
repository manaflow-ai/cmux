#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Rows above the Workspaces row being read that grow or shrink in place leave it where it is on
/// screen (Aziz's recording, DEV 35a4e710 with `stress.mockAgents`, 2026-12-03: "so much vertical
/// shifts"). An idle row with no branch, folder or Mac to name is the name line alone; when its
/// agent starts working it gains the status line ("Claude is working · …") and grows, and when it
/// goes idle again it shrinks. The list redrew such rows in place (`reconfigureShown`) with no
/// regard for the reader, so every row above it that changed pushed the row being read a line down
/// or pulled it up. Option B of the list rewrite (Aziz): the row being read never moves; rows below
/// a changed row move; rows off screen change silently when they come on.
@MainActor
@Suite(.serialized) struct WorkspacesRowsGrowInPlaceTests {
    struct Host {
        let window: UIWindow
        let list: WorkspacesListController
        let view: WorkspacesCollectionView
        let actions: WorkspacesCollectionActions
    }

    enum Change: String, CustomStringConvertible, CaseIterable {
        /// The rows above the reader gain their status line.
        case grow
        /// The rows above the reader lose it.
        case shrink
        var description: String { rawValue }
    }

    enum Finger: String, CustomStringConvertible, CaseIterable {
        case atRest, resting
        var description: String { rawValue }
    }

    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    /// A row with nothing to say on line 2 while idle (no branch, no folder, no Mac name): one line;
    /// working, it says "Claude is working": two.
    static func row(_ index: Int, working: Bool) -> WorkspacesListItem {
        let ws = Workspace(id: "w\(index)", macID: "mac-1", title: "agent \(index)", directory: "", branch: nil, tabs: [],
                           lastActivityAt: now)
        return .row(WorkspaceRowModel(workspace: ws, status: working ? .working : .idle, isStale: false, tracksMacData: false,
                                      canManage: true, canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    static func model(_ count: Int, working: Set<Int>, version: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let ids = (0..<count).map { WorkspacesListModel.rowID("w\($0)") }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        for index in 0..<count { model.items[ids[index]] = row(index, working: working.contains(index)) }
        model.version = version
        return model
    }

    private func host(_ category: UIContentSizeCategory) -> Host {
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
        window.traitOverrides.preferredContentSizeCategory = category
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return Host(window: window, list: list, view: view, actions: actions)
    }

    /// Lets the main run loop turn (the list applies at the end of the turn its updates came in).
    private func turn() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }

    @Test(arguments: Change.allCases, Finger.allCases)
    func rowsAboveTheReaderThatGrowOrShrinkLeaveItInPlace(_ change: Change, _ finger: Finger) throws {
        try check(change, finger, category: .large)
    }

    @Test(arguments: Change.allCases)
    func atTheLargestTextToo(_ change: Change) throws {
        try check(change, .atRest, category: .accessibilityExtraExtraExtraLarge)
    }

    private func check(_ change: Change, _ finger: Finger, category: UIContentSizeCategory) throws {
        let host = host(category)
        defer { host.window.isHidden = true }
        let count = 120
        // Shrink: every row starts working (two lines); grow: every row starts idle (one line).
        let all = Set(0..<count)
        let base = Self.model(count, working: change == .shrink ? all : [], version: 1)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        // Lay every row out at its measured height.
        var offset: CGFloat = 0
        while offset < 3000 {
            host.view.contentOffset.y = offset
            host.view.layoutIfNeeded()
            offset += host.view.bounds.height / 2
        }
        // Row 20 peeks under the bar (most of it above the list's top), so row 21 is the row being read.
        // Placed until the layout holds still: at the largest text a pass can still size rows above
        // row 20 (a hosted row's second measurement), which moves it after the offset is set.
        let peek = 20
        for _ in 0..<5 {
            let frame = try #require(host.view.layoutAttributesForItem(at: IndexPath(item: peek, section: 0))?.frame)
            let wanted = frame.minY + frame.height * 0.7 - host.view.adjustedContentInset.top
            guard abs(host.view.contentOffset.y - wanted) > 0.25 else { break }
            host.view.contentOffset.y = wanted
            host.view.layoutIfNeeded()
            turn()
            host.view.layoutIfNeeded()
        }
        if finger == .resting { host.list.fingerMoves = { _ in true } }
        let anchor = try #require(host.list.readingAnchor()?.ids.first, "no row being read")
        #expect(anchor.id == WorkspacesListModel.rowID("w\(peek + 1)"), "the row being read is \(anchor.id)")
        // Every row above the reader changes: the one peeking on screen, and the ones off screen above it.
        let changed = Set(0...peek)
        let working = change == .shrink ? all.subtracting(changed) : changed
        let reconfigured = host.list.reconfigureCount
        // A patched model, as `WorkspacesList` builds one for rows that changed in place.
        var next = Self.model(count, working: working, version: 2)
        next.patchedFrom = 1
        next.patchedItems = Set(changed.map { WorkspacesListModel.rowID("w\($0)") })
        host.list.update(model: next, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        #expect(host.list.reconfigureCount > reconfigured, "the peeking row was not redrawn in place")
        let after = try #require(host.list.readingAnchor()?.ids.first { $0.id == anchor.id }, "the row being read went off screen")
        #expect(abs(after.delta - anchor.delta) <= 0.5,
                "the row being read moved \(after.delta - anchor.delta) pt when the rows above it \(change) (\(finger), \(category.rawValue))")
        #expect(host.list.unsettledRestoreCount == 0, "the restore ran out of passes")
    }
}
#endif
