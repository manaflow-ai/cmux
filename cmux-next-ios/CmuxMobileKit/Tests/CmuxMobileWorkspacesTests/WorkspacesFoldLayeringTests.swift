#if os(iOS)
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Aziz, 2026-12-02: a workspace group's fold stuttered. Folding it slid the rows under it up
/// over its fading rows, and the clear group header that slid with them showed those rows' text
/// through it (unfolding did the same the other way). The rows a fold removes or adds fade
/// beneath the rows that move (`WorkspacesListLayout`), and every cell is opaque in the page's
/// color, so what slides covers them.
@MainActor
@Suite struct WorkspacesFoldLayeringTests {
    private func model(_ ids: [String]) -> WorkspacesListModel {
        WorkspacesListModel(sections: [ListSectionIDs(id: "recent", items: ids)],
                            items: Dictionary(uniqueKeysWithValues: ids.map { ($0, WorkspacesListItem.title($0)) }))
    }

    private func frames(for seconds: Double = 3, until done: () -> Bool) async {
        let deadline = CACurrentMediaTime() + seconds
        while !done(), CACurrentMediaTime() < deadline { await Task.yield() }
    }

    private func rig() -> (WorkspacesListController, UICollectionView, UIWindow, WorkspacesCollectionActions) {
        let list = WorkspacesListController(control: WorkspacesListControl())
        let view = list.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        let actions = WorkspacesCollectionActions(
            row: { _ in preconditionFailure("no rows") },
            content: { id, _ in AnyView(Text(id).frame(height: 44)) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        return (list, view, window, actions)
    }

    private func cells(_ view: UICollectionView) -> [UICollectionViewCell] {
        view.subviews.compactMap { $0 as? UICollectionViewCell }.filter { !$0.isHidden }
    }

    /// Folding: the group's two rows go; while they fade they sit beneath every other cell.
    @Test func foldedRowsFadeBeneathTheRowsThatSlideUp() async {
        let (list, view, window, actions) = rig()
        defer { window.isHidden = true }
        let open = ["group.frontend", "frontend.1", "frontend.2", "group.infra", "cmux.com", "fleet"]
        list.update(model: model(open), actions: actions, animated: false, membershipKey: 0)
        await frames { list.applyCount == 1 }
        view.layoutIfNeeded()
        #expect(cells(view).count == open.count)

        list.update(model: model(["group.frontend", "group.infra", "cmux.com", "fleet"]), actions: actions, animated: true, membershipKey: 1)
        await frames { list.applyCount == 2 }
        let below = cells(view).filter { $0.layer.zPosition < 0 }
        let level = cells(view).filter { $0.layer.zPosition >= 0 }
        #expect(below.count == 2, "the two folded rows fade beneath the others (zPositions \(cells(view).map(\.layer.zPosition)))")
        #expect(level.count == 4)
    }

    /// Unfolding: the group's rows come in beneath the rows that slide down to make room.
    @Test func unfoldedRowsComeInBeneathTheRowsThatSlideDown() async {
        let (list, view, window, actions) = rig()
        defer { window.isHidden = true }
        list.update(model: model(["group.frontend", "group.infra", "cmux.com", "fleet"]), actions: actions, animated: false, membershipKey: 0)
        await frames { list.applyCount == 1 }
        view.layoutIfNeeded()

        list.update(model: model(["group.frontend", "frontend.1", "frontend.2", "group.infra", "cmux.com", "fleet"]), actions: actions,
                    animated: true, membershipKey: 1)
        await frames { list.applyCount == 2 }
        view.layoutIfNeeded()
        let below = cells(view).filter { $0.layer.zPosition < 0 }
        #expect(below.count == 2, "the two unfolded rows come in beneath the others (zPositions \(cells(view).map(\.layer.zPosition)))")
    }

    /// Every cell, a group header or a title as much as a row, is opaque: a clear header sliding
    /// over a fading row showed that row's text through it.
    @Test func everyCellIsOpaque() async {
        let (list, view, window, actions) = rig()
        defer { window.isHidden = true }
        list.update(model: model(["title.recent", "group.frontend", "group.infra"]), actions: actions, animated: false, membershipKey: 0)
        await frames { list.applyCount == 1 }
        view.layoutIfNeeded()
        let shown = cells(view)
        #expect(shown.count == 3)
        for cell in shown {
            var alpha: CGFloat = 0
            cell.backgroundConfiguration?.backgroundColor?.getWhite(nil, alpha: &alpha)
            #expect(alpha == 1, "a clear cell: \(String(describing: cell.backgroundConfiguration?.backgroundColor))")
        }
    }
}
#endif
