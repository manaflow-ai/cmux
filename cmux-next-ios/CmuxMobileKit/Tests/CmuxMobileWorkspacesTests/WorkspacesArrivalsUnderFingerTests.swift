#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Rows the Mac adds above the Workspaces row being read while a finger is on the list, resting or
/// mid-drag (gap audit A, SH-11; WorkspacesStressUITests' drags and held finger: the list sees the
/// same tracking flags for both, so one path serves them). The list counts a finger on it as moving
/// (`isScrolling`), so such a change applies without animation and the list restores the row being
/// read itself (`readingAnchor`, `restore`). That row must stay where it is on screen: a new
/// workspace at the top of Recent, or a row from below the screen into a Needs You section over
/// Recent (a new section above the reader, with its title, as the list builds it). At the default
/// text size and the largest, where every row is far from the list's estimated height.
@MainActor
@Suite(.serialized) struct WorkspacesArrivalsUnderFingerTests {
    struct Host {
        let window: UIWindow
        let list: WorkspacesListController
        let view: WorkspacesCollectionView
        let actions: WorkspacesCollectionActions
    }

    enum Arrival: String, CustomStringConvertible, CaseIterable {
        case newWorkspace, needsYou
        var description: String { rawValue }
    }

    static let now = Date(timeIntervalSince1970: 2_000_000_000)

    enum TextSize: String, CustomStringConvertible, CaseIterable {
        case standard, largest
        var description: String { rawValue }
        var category: UIContentSizeCategory {
            switch self {
            case .standard: .large
            case .largest: .accessibilityExtraExtraExtraLarge
            }
        }
    }

    static func row(_ index: Int, status: WorkspaceStatus = .idle) -> WorkspacesListItem {
        let ws = Workspace(id: "w\(index)", macID: "mac-1", title: "agent \(index)", directory: "~/p\(index)",
                           branch: "main", tabs: [], lastActivityAt: now)
        return .row(WorkspaceRowModel(workspace: ws, status: status, isStale: false, tracksMacData: false, canManage: true,
                                      canArrange: true, canDuplicate: true, canMoveUp: false, canMoveDown: false))
    }

    static func model(_ count: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let ids = (0..<count).map { WorkspacesListModel.rowID("w\($0)") }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        for index in 0..<count { model.items[ids[index]] = row(index) }
        model.version = 1
        return model
    }

    static func arriving(_ arrival: Arrival, to base: WorkspacesListModel) -> WorkspacesListModel {
        var next = base
        switch arrival {
        case .newWorkspace:
            let key = WorkspacesListModel.rowID("w999")
            next.items[key] = row(999)
            next.sections[0].items.insert(key, at: 0)
        case .needsYou:
            // As `WorkspacesList` builds it: the section's title, then the row, now needing you.
            let key = WorkspacesListModel.rowID("w190")
            next.sections[0].items.removeAll { $0 == key }
            next.items["title.needs"] = .title("Needs You")
            next.items[key] = row(190, status: .needsYou)
            next.sections.insert(ListSectionIDs(id: "needs", items: ["title.needs", key]), at: 0)
        }
        next.version = base.version + 1
        return next
    }

    private func host(textSize: TextSize) -> Host {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let list = WorkspacesListController(control: WorkspacesListControl())
        // The list as it was before live structure became the default (`WorkspacesLiveStructure`, the
        // `off` switch): these pin its rules (reorders held while the list moves, animated at rest).
        list.liveStructureOverride = false
        let view = list.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.traitOverrides.preferredContentSizeCategory = textSize.category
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

    /// Lays out the rows down to `y`, so their heights are measured, not estimated.
    private func measureRows(_ host: Host, through y: CGFloat) {
        var offset: CGFloat = 0
        while offset < y {
            host.view.contentOffset.y = offset
            host.view.layoutIfNeeded()
            offset += host.view.bounds.height / 2
        }
    }

    @Test(arguments: Arrival.allCases, TextSize.allCases)
    func rowsArrivingAboveTheRowBeingReadUnderARestingFingerLeaveItInPlace(_ arrival: Arrival, _ textSize: TextSize) throws {
        let host = host(textSize: textSize)
        defer { host.window.isHidden = true }
        let base = Self.model(200)
        host.list.update(model: base, actions: host.actions, animated: false, membershipKey: 0)
        turn()
        host.view.layoutIfNeeded()
        measureRows(host, through: 2600)
        host.view.contentOffset.y = 2000
        host.view.layoutIfNeeded()
        // A finger rests on the list (UIKit's tracking flag, which a test cannot set).
        host.list.fingerMoves = { _ in true }
        #expect(host.list.isScrolling(now: CACurrentMediaTime()), "a finger on the list counts as scrolling")
        let anchor = try #require(host.list.readingAnchor()?.ids.first)
        let animated = host.list.animatedApplyCount
        host.list.update(model: Self.arriving(arrival, to: base), actions: host.actions, animated: false, membershipKey: 1)
        turn()
        host.view.layoutIfNeeded()
        #expect(host.list.animatedApplyCount == animated, "no animation under a finger (\(arrival), \(textSize))")
        #expect(host.list.unsettledRestoreCount == 0, "the restore ran out of passes (\(arrival), \(textSize))")
        let after = try #require(host.list.readingAnchor()?.ids.first { $0.id == anchor.id })
        #expect(abs(after.delta - anchor.delta) <= 0.5,
                "the row being read moved \(after.delta - anchor.delta) pt under a resting finger (\(arrival), \(textSize))")
    }
}
#endif
