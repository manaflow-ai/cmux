#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list's VoiceOver tree as the UICollectionView list's reads (the verifier at e24ba45d):
/// - a section's title is a header only, a group header a header and a button, a row a button;
/// - a group header says its state once (its value already reads "Collapsed, 3 workspaces"; the list added ", collapsed");
/// - every row of the list is an element, not only the ones drawn, and VoiceOver moving to one off screen scrolls it in.
@MainActor
@Suite(.serialized) struct WorkspacesMetalVoiceOverTreeTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }

    private static func model(rows count: Int) -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let group = MacWorkspaceGroup(id: "g", name: "Ship")
        var ids = ["title.recent", "group.g"]
        model.items["title.recent"] = .title("Recent")
        model.items["group.g"] = .group(WorkspaceGroupHeaderModel(group: group, macID: "mac-1", count: count, canEdit: true))
        for index in 0..<count {
            let id = WorkspacesListModel.rowID("w\(index)")
            ids.append(id)
            let ws = Workspace(id: "w\(index)", macID: "mac-1", title: "agent \(index)", directory: "~/p\(index)",
                               branch: "main", tabs: [], lastActivityAt: WorkspacesApplyPerFrameTests.now)
            model.items[id] = .row(WorkspaceRowModel(
                workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true, canArrange: true,
                canDuplicate: true, canMoveUp: index > 0, canMoveDown: index < count - 1))
        }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        model.version = 1
        return model
    }

    private func host(rows: Int) throws -> (WorkspacesMetalController, MetalListView, UIWindow) {
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        controller.update(model: Self.model(rows: rows), actions: actions,
                          metal: WorkspacesMetalActions(tap: { _, _ in }, pressBegan: { _, _ in }, accessibility: { _, _, _ in }),
                          animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<4 { turn() }
        return (controller, try #require(controller.list), window)
    }

    private func elements(_ list: MetalListView) -> [UIAccessibilityElement] {
        (list.accessibilityElements ?? []).compactMap { $0 as? UIAccessibilityElement }.filter(\.isAccessibilityElement)
    }

    @Test func titlesAreHeadersGroupsAreHeaderButtonsAndSayTheirStateOnce() throws {
        let (_, list, window) = try host(rows: 3)
        defer { window.isHidden = true }
        let all = elements(list)
        let title = try #require(all.first { $0.accessibilityLabel == "Recent" })
        #expect(title.accessibilityTraits.contains(.header))
        #expect(!title.accessibilityTraits.contains(.button), "a section's title is no button")
        let group = try #require(all.first { $0.accessibilityLabel?.hasPrefix("Ship") == true })
        #expect(group.accessibilityTraits.contains(.header) && group.accessibilityTraits.contains(.button))
        let value = group.accessibilityValue ?? ""
        #expect(!value.lowercased().hasSuffix(", expanded") && !value.lowercased().hasSuffix(", collapsed"),
                "the state is said once: \(value)")
        let row = try #require(all.first { $0.accessibilityLabel?.hasPrefix("agent 0") == true })
        #expect(row.accessibilityTraits.contains(.button) && !row.accessibilityTraits.contains(.header))
    }

    /// A group header's element is its button, not its row: the UIKit list's read {{0, 713.7}, {382, 29.7}} where
    /// the Metal row's read {{0, 709.7}, {402, 33.7}} (5965d27a), so VoiceOver's outline sat 10 pt off its centre.
    @Test func aGroupHeadersElementIsItsButtonsBox() throws {
        let (_, list, window) = try host(rows: 3)
        defer { window.isHidden = true }
        let all = elements(list)
        let group = try #require(all.first { $0.accessibilityLabel?.hasPrefix("Ship") == true })
        let index = try #require(list.engine.index(of: "group.g"))
        let slot = try #require(list.engine.slotFrame(index))
        let frame = group.accessibilityFrameInContainerSpace
        #expect(abs(frame.minY - (slot.minY + 4)) < 0.01 && abs(frame.height - (slot.height - 4)) < 0.01, "\(frame) in \(slot)")
        #expect(frame.minX == slot.minX && abs(frame.width - (slot.width - 20)) < 0.01, "\(frame) in \(slot)")
        let row = try #require(all.first { $0.accessibilityLabel?.hasPrefix("agent 0") == true })
        #expect(row.accessibilityFrameInContainerSpace.width == slot.width, "a row's element is its whole slot")
    }

    @Test func everyRowIsReachableAndFocusScrollsItIn() throws {
        // Enough rows that some stay `pending` whatever the near window is (the full kit run at 08fbbd85 held 82 of
        // 200 pending and read 118; run alone, every row of 200 was converted and the test passed without them).
        let count = 600
        let (controller, list, window) = try host(rows: count)
        defer { window.isHidden = true }
        #expect(!controller.snapshots.pending.isEmpty, "some rows are held pending")
        let rows = elements(list).filter { $0.accessibilityLabel?.hasPrefix("agent ") == true }
        let lastID = WorkspacesListModel.rowID("w\(count - 1)")
        let lastItem = list.engine.item(lastID)
        #expect(rows.count == count, """
            every row, drawn or not: \(rows.count) of \(list.accessibilityElements?.count ?? -1) elements, \
            \(elements(list).count) with words, \(list.engine.items.count) items; \
            last row: \(String(describing: lastItem?.row.content(as: WorkspacesMetalContent.self)?.body)), \
            presenter says \(lastItem.map { controller.presenter.accessibility(for: $0.row).label } ?? "no item"), \
            spoken \(controller.spokenContent(lastID)?.label ?? "nil"), closure \(controller.presenter.pendingSpoken != nil)
            """)
        #expect(list.engine.drawnRows.count < count)
        let last = try #require(rows.last)
        #expect(last.accessibilityLabel?.hasPrefix("agent \(count - 1)") == true)
        #expect(last.accessibilityFrameInContainerSpace.minY > list.bounds.height, "the last row's slot is below the screen")
        let before = list.engine.offset
        last.accessibilityElementDidBecomeFocused()
        #expect(list.engine.offset > before, "VoiceOver on a row off screen scrolls it in")
        let frame = last.accessibilityFrameInContainerSpace
        #expect(frame.minY >= 0 && frame.maxY <= list.bounds.height + 0.5, "\(frame)")
    }
}
#endif
