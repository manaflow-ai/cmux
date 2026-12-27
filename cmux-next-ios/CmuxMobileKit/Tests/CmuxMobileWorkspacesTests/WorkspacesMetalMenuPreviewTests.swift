#if os(iOS)
@preconcurrency import CmuxMetalList
@preconcurrency import CmuxMetalListCore
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The UICollectionView list's menu lifts the cell itself, so its slot is empty under the menu. The Metal list drew the
/// row at its slot under the lifted preview too, and that copy showed through the menu's translucent platter as it
/// rose (WorkspacesMetalParityUITests' rename clip, every run to f12c7d8f: lines of the row merged with the menu's).
@MainActor
@Suite(.serialized) struct WorkspacesMetalMenuPreviewTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    @Test func aRowIsClearWhileItsMenuPreviewShows() throws {
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        window.rootViewController = screen
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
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
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        // The preview's image at once: a held row's preview stays clear until its image lands (`+HoldImages`).
        list.drawsRowImagesAtOnce()
        let id = WorkspacesListModel.rowID("w2")
        func opacity() -> CGFloat? {
            list.engine.frame(at: CACurrentMediaTime()).rows.first { $0.id == id && $0.index != nil }?.opacity
        }
        #expect(opacity() == 1)

        let interaction = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        let highlight = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 highlightPreviewForItemWithIdentifier: id as NSString))
        #expect(opacity() == 1, "a preview made but not shown hides nothing")
        // The system shows it in its own container in the window.
        let container = UIView(frame: window.bounds)
        window.addSubview(container)
        container.addSubview(highlight.view)
        #expect(opacity() == 0, "the preview stands in for the row: no second copy under the menu")
        // Dismissal: its own preview (the row still found, though clear), shown as the highlight's goes.
        let dismissal = try #require(list.contextMenuInteraction(interaction, configuration: configuration,
                                                                 dismissalPreviewForItemWithIdentifier: id as NSString))
        container.addSubview(dismissal.view)
        highlight.view.removeFromSuperview()
        #expect(opacity() == 0, "still clear while the dismissal preview flies back")
        dismissal.view.removeFromSuperview()
        #expect(opacity() == 1, "the row is back once the system is done with its previews")
        #expect(list.engine.previewedRows.isEmpty)
    }

    /// The row is clear from the menu's start, before the system puts any preview in a window (it did that a frame or
    /// more into the lift: 3 frames of the row in its slot under the rising preview, rename clip at 6816e940), and back
    /// once the menu's end has run.
    @Test func aRowIsClearFromTheMenusStartToItsEnd() throws {
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        window.rootViewController = screen
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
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
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        // The preview's image at once: a held row's preview stays clear until its image lands (`+HoldImages`).
        list.drawsRowImagesAtOnce()
        let id = WorkspacesListModel.rowID("w2")
        func opacity() -> CGFloat? {
            list.engine.frame(at: CACurrentMediaTime()).rows.first { $0.id == id && $0.index != nil }?.opacity
        }
        let interaction = UIContextMenuInteraction(delegate: list)
        let configuration = UIContextMenuConfiguration(identifier: id as NSString, previewProvider: nil, actionProvider: nil)
        _ = list.contextMenuInteraction(interaction, configuration: configuration,
                                        highlightPreviewForItemWithIdentifier: id as NSString)
        #expect(opacity() == 1)
        list.contextMenuInteraction(interaction, willDisplayMenuFor: configuration, animator: nil)
        #expect(opacity() == 0, "clear as the menu starts, no preview in a window yet")
        let ending = FakeMenuAnimator()
        list.contextMenuInteraction(interaction, willEndFor: configuration, animator: ending)
        #expect(opacity() == 0, "still clear while the menu goes")
        ending.finish()
        #expect(opacity() == 1, "back once the menu's end has run")
        #expect(list.engine.previewedRows.isEmpty)
        // An end with no start (a press let go before the menu) changes nothing.
        list.contextMenuInteraction(interaction, willEndFor: configuration, animator: nil)
        #expect(opacity() == 1)
    }
}

@MainActor private final class FakeMenuAnimator: NSObject, UIContextMenuInteractionAnimating {
    var previewViewController: UIViewController? { nil }
    private var completions: [() -> Void] = []
    func addAnimations(_ animations: @escaping () -> Void) {}
    func addCompletion(_ completion: @escaping () -> Void) { completions.append(completion) }
    func finish() { completions.forEach { $0() } }
}
#endif
