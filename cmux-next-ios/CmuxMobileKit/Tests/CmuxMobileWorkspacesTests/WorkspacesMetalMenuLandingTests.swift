#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The menu's dismissal preview flies back to its row's slot and stays there until UIKit takes it out of its window, a
/// commit or more after the menu's end runs. The Metal list drew the row only when the preview left, a commit after:
/// every Metal pin clip in round 2 showed the slot empty for one capture 17 to 62 ms after the menu's completions, the
/// UIKit list's never. The row now draws under the landed preview as the menu's end runs.
@MainActor
@Suite(.serialized) struct WorkspacesMetalMenuLandingTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    private func shown() throws -> (UIWindow, WorkspacesMetalController, WorkspacesCollectionActions, MetalListView) {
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
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        controller.applyPending()
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        list.drawsRowImagesAtOnce()
        return (window, controller, actions, list)
    }

    @Test func theRowDrawsUnderItsLandedDismissalPreviewAsTheMenuEnds() throws {
        let (window, controller, _, list) = try shown()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let id = WorkspacesListModel.rowID("w2")
        func opacity() -> CGFloat? {
            list.engine.frame(at: CACurrentMediaTime()).rows.first { $0.id == id && $0.index != nil }?.opacity
        }
        let interaction = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        let highlight = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        list.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
        container.addSubview(highlight.view)
        #expect(opacity() == 0)
        let dismissal = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 dismissalPreviewForItemWithIdentifier: id as NSString))
        container.addSubview(dismissal.view)
        highlight.view.removeFromSuperview()
        let ending = FakeLandingAnimator()
        list.contextMenuInteraction(interaction, willEndFor: configuration, animator: ending)
        #expect(opacity() == 0, "clear while the dismissal flies back")
        ending.finish()
        #expect(dismissal.view.window != nil, "the system still shows its preview on the slot")
        #expect(opacity() == 1, "the row is drawn under the landed preview, before the preview goes")
        #expect(list.engine.previewedRows.isEmpty)
        dismissal.view.removeFromSuperview()
        #expect(opacity() == 1, "the preview's removal uncovers the row: no frame with the slot empty")
        #expect(list.engine.previewedRows.isEmpty)
    }

    @Test func aRowTheMenuMovedStaysClearUntilItsPreviewGoes() throws {
        let (window, controller, actions, list) = try shown()
        defer { window.isHidden = true; withExtendedLifetime(controller) {} }
        let id = WorkspacesListModel.rowID("w2")
        func opacity() -> CGFloat? {
            list.engine.frame(at: CACurrentMediaTime()).rows.first { $0.id == id && $0.index != nil }?.opacity
        }
        let interaction = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        list.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
        let dismissal = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 dismissalPreviewForItemWithIdentifier: id as NSString))
        container.addSubview(dismissal.view)
        // The menu's action moves the row to the top (a pin): its slot is no longer under the preview's target.
        var moved = WorkspacesApplyPerFrameTests.model(6, version: 2)
        moved.sections[0].items.removeAll { $0 == id }
        moved.sections[0].items.insert(id, at: 0)
        controller.update(model: moved, actions: actions, animated: false, membershipKey: 0)
        controller.applyPending()
        _ = list.drawWithCommit()
        let ending = FakeLandingAnimator()
        list.contextMenuInteraction(interaction, willEndFor: configuration, animator: ending)
        ending.finish()
        #expect(opacity() == 0, "a moved row never shows beside the preview flying to its old slot")
        dismissal.view.removeFromSuperview()
        #expect(opacity() == 1, "back once the preview goes")
    }
}

@MainActor private final class FakeLandingAnimator: NSObject, UIContextMenuInteractionAnimating {
    var previewViewController: UIViewController? { nil }
    private var completions: [() -> Void] = []
    func addAnimations(_ animations: @escaping () -> Void) {}
    func addCompletion(_ completion: @escaping () -> Void) { completions.append(completion) }
    func finish() { completions.forEach { $0() } }
}
#endif
