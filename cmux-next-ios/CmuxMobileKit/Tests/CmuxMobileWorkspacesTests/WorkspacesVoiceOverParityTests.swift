#if os(iOS)
@preconcurrency import CmuxMetalList
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// What VoiceOver reads and offers on the Workspaces list is the same in both lists: each row's label in the same
/// order, the same custom actions (Pin, Move Workspace Up/Down, Rename, Duplicate, Close) in the same order, and
/// Move Workspace Down on a row reaches the owner as that action on that row. The elements are the ones VoiceOver
/// walks: the UICollectionView list's SwiftUI cells, and the Metal list's `accessibilityElements`.
@MainActor
@Suite(.serialized) struct WorkspacesVoiceOverParityTests {
    struct Element {
        let label: String
        let actions: [String]
        let object: NSObject
    }

    static func model() -> WorkspacesListModel {
        var model = WorkspacesListModel()
        let count = 5
        let ids = (0..<count).map { WorkspacesListModel.rowID("w\($0)") }
        model.sections = [ListSectionIDs(id: "recent", items: ids)]
        for index in 0..<count {
            let ws = Workspace(id: "w\(index)", macID: "mac-1", title: "agent \(index)", directory: "~/p\(index)",
                               branch: "main", tabs: [], lastActivityAt: WorkspacesApplyPerFrameTests.now)
            model.items[ids[index]] = .row(WorkspaceRowModel(
                workspace: ws, status: .idle, isStale: false, tracksMacData: false, canManage: true, canArrange: true,
                canDuplicate: true, canMoveUp: index > 0, canMoveDown: index < count - 1))
        }
        model.version = 1
        return model
    }

    /// Every accessibility element under `object`, in VoiceOver's order.
    static func elements(_ object: NSObject) -> [NSObject] {
        if object.isAccessibilityElement { return [object] }
        if let children = object.accessibilityElements, !children.isEmpty {
            return children.compactMap { $0 as? NSObject }.flatMap(elements)
        }
        guard let view = object as? UIView, !view.isHidden else { return [] }
        let count = view.accessibilityElementCount()
        if count != NSNotFound, count > 0 {
            return (0..<count).compactMap { view.accessibilityElement(at: $0) as? NSObject }.flatMap(elements)
        }
        return view.subviews.sorted { $0.frame.minY < $1.frame.minY }.flatMap(elements)
    }

    static func rows(_ root: NSObject) -> [Element] {
        elements(root).compactMap { object in
            guard let label = object.accessibilityLabel, label.contains("agent") else { return nil }
            return Element(label: label, actions: (object.accessibilityCustomActions ?? []).map(\.name), object: object)
        }
    }

    private func window(_ view: UIView) -> UIWindow {
        let screen = UIViewController()
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = screen
        window.makeKeyAndVisible()
        return window
    }

    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.1)) }

    @Test func bothListsReadAndOfferTheSameAndMoveDownReachesTheOwner() throws {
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

        let old = WorkspacesListController(control: WorkspacesListControl())
        let oldWindow = window(old.makeView())
        defer { oldWindow.isHidden = true }
        old.update(model: Self.model(), actions: actions, animated: false, membershipKey: 0)
        turn()

        let metal = WorkspacesMetalController(control: WorkspacesListControl())
        let metalWindow = window(metal.makeView())
        defer { metalWindow.isHidden = true }
        var asked: [(String, String)] = []
        metal.update(model: Self.model(), actions: actions,
                     metal: WorkspacesMetalActions(tap: { _, _ in }, pressBegan: { _, _ in },
                                                   accessibility: { id, _, name in asked.append((id, name)) },
                                                   rename: { _, _, _ in }),
                     animated: false, membershipKey: 0)
        turn()

        let oldRows = Self.rows(oldWindow)
        let metalRows = Self.rows(try #require(metal.list))
        #expect(oldRows.count == 5, "UIKit list elements: \(Self.elements(oldWindow).map { $0.accessibilityLabel ?? "-" })")
        #expect(metalRows.map(\.label) == oldRows.map(\.label))
        #expect(metalRows.map(\.actions) == oldRows.map(\.actions),
                "UIKit: \(oldRows.map(\.actions))\nMetal: \(metalRows.map(\.actions))")
        // The second row's Move Workspace Down, as VoiceOver performs it: the action's handler.
        let name = WorkspacesMetalActionName.moveDown
        let oldMove = try #require(oldRows.dropFirst().first?.object.accessibilityCustomActions?.first { $0.name == name })
        let metalMove = try #require(metalRows.dropFirst().first?.object.accessibilityCustomActions?.first { $0.name == name })
        #expect(oldMove.actionHandler?(oldMove) == true)
        #expect(metalMove.actionHandler?(metalMove) == true)
        #expect(asked.map(\.0) == [WorkspacesListModel.rowID("w1")])
        #expect(asked.map(\.1) == [name])
    }
}
#endif
