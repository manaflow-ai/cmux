#if os(iOS)
@preconcurrency import CmuxMetalList
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The Metal list's swipe actions as the UICollectionView list's system swipe has them:
/// - the swipe begins only for a mostly horizontal pan (e3fc38f4 renamed the pan for the shell, and the controller's
///   gate still looked for the old name, so every pan began a swipe);
/// - the first action (Close) sits at the trailing edge, as UIKit lays trailing actions out (the Metal list laid them
///   out first-left, so Close sat beside the row);
/// - an open row shows its live state (it showed the image taken when it opened).
@MainActor
@Suite(.serialized) struct WorkspacesMetalSwipeParityTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    private struct Host {
        let controller: WorkspacesMetalController
        let window: UIWindow
        let actions: WorkspacesCollectionActions
    }

    private func host() -> Host {
        RowSwipeActions.shared.closeAll()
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
        // The UIKit list's order: Close, Mark as Read, Rename.
        let close = UIContextualAction(style: .destructive, title: "Close") { _, _, done in done(true) }
        let mark = UIContextualAction(style: .normal, title: "Mark as Read") { _, _, done in done(true) }
        let rename = UIContextualAction(style: .normal, title: "Rename") { _, _, done in done(true) }
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(EmptyView()) },
            menu: { _, _ in nil },
            swipe: { _, _ in
                let configuration = UISwipeActionsConfiguration(actions: [close, mark, rename])
                configuration.performsFirstActionWithFullSwipe = false
                return configuration
            },
            refresh: nil
        )
        controller.update(model: WorkspacesApplyPerFrameTests.model(6, version: 1), actions: actions, animated: false,
                          membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        return Host(controller: controller, window: window, actions: actions)
    }

    @Test func aPanAtRestIsNoSwipe() throws {
        let host = host()
        defer { host.window.isHidden = true; RowSwipeActions.shared.closeAll() }
        let list = try #require(host.controller.list)
        let pan = try #require((list.scrollView.gestureRecognizers ?? [])
            .first { $0.name == RowSwipeActions.panName } as? UIPanGestureRecognizer)
        // No horizontal motion: the controller's gate says no (it said yes to every pan when it missed the name).
        #expect(host.controller.gestureRecognizerShouldBegin(pan) == false)
    }

    @Test func theFirstActionSitsAtTheTrailingEdge() throws {
        let host = host()
        defer { host.window.isHidden = true; RowSwipeActions.shared.closeAll() }
        let id = WorkspacesListModel.rowID("w2")
        host.controller.openSwipe(id)
        let swipe = try #require(host.controller.swipe)
        host.controller.setSwipeOffset(-swipe.openWidth, animated: false)
        // Laid out as a frame lays it out before it shows (each capsule's place is its action's `layoutSubviews`).
        swipe.container.layoutIfNeeded()
        #expect(swipe.buttons.map(\.accessibilityLabel) == ["Close", "Mark as Read", "Rename"])
        // The UIKit list's look on iOS 26 and later (its parity run's video): capsules 60 x 33 pt, 10 pt apart and from
        // the trailing edge, Close there; Rename, Mark as Read, Close left to right; the row opens by 220 pt.
        let pills = swipe.buttons.map { $0.pill.convert($0.pill.bounds, to: swipe.container) }
        let width = swipe.container.bounds.width
        #expect(swipe.openWidth == 220)
        for (index, pill) in pills.enumerated() {
            #expect(abs(pill.width - 60) < 0.5 && abs(pill.height - 33) < 0.5, "\(index): \(pill)")
            #expect(abs(pill.maxX - (width - 10 - 70 * CGFloat(index))) < 0.5, "\(index): \(pill)")
        }
        // The capsule and its title are centred on the row.
        let first = swipe.buttons[0]
        #expect(abs(first.frame.midY - swipe.container.bounds.midY) < 0.5)
        #expect(first.title.frame.minY >= first.pill.frame.maxY + 3.5)
    }

    /// An action shows once the row has slid past its slot's trailing edge, and hides below it: Close at 10 pt, Mark as
    /// Read at 80, Rename at 150 (the UIKit list's, frame by frame in its parity run's video).
    @Test func eachActionShowsAsTheRowPassesItsSlot() throws {
        let host = host()
        defer { host.window.isHidden = true; RowSwipeActions.shared.closeAll() }
        host.controller.openSwipe(WorkspacesListModel.rowID("w2"))
        let swipe = try #require(host.controller.swipe)
        for (room, shown) in [(5.0, 0), (12, 1), (79, 1), (81, 2), (149, 2), (151, 3), (40, 1)] {
            host.controller.setSwipeOffset(-CGFloat(room), animated: false)
            #expect(swipe.buttons.filter(\.revealed).count == shown, "room \(room)")
        }
    }

    /// The reveal springs on the UIKit list's spring, response 0.5 s and damping 0.73, fitted to its capsules frame by
    /// frame. It was a 1.1 s response: the settle time read as the response, so each capsule grew in twice as slowly.
    @Test func theRevealSpringsOnTheUIKitListsSpring() throws {
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let host = host()
        defer { host.window.isHidden = true; RowSwipeActions.shared.closeAll() }
        host.controller.openSwipe(WorkspacesListModel.rowID("w2"))
        let swipe = try #require(host.controller.swipe)
        host.controller.setSwipeOffset(0, animated: false)
        let close = swipe.buttons[0]
        #expect(!close.revealed)
        close.reveal(true, animated: true)
        let springs = (close.layer.animationKeys() ?? []).compactMap { close.layer.animation(forKey: $0) as? CASpringAnimation }
        let spring = try #require(springs.first, "the reveal adds a spring to the action's layer")
        let damping = spring.damping / (2 * (spring.stiffness * spring.mass).squareRoot())
        let response = 2 * Double.pi * (spring.mass / spring.stiffness).squareRoot()
        #expect(abs(response - 0.5) < 0.03, "response \(response)")
        #expect(abs(damping - 0.73) < 0.02, "damping \(damping)")
    }

    @Test func anOpenRowShowsItsLiveState() throws {
        let host = host()
        defer { host.window.isHidden = true; RowSwipeActions.shared.closeAll() }
        let id = WorkspacesListModel.rowID("w2")
        host.controller.openSwipe(id)
        let swipe = try #require(host.controller.swipe)
        let before = try #require(swipe.row.image)
        let shown = swipe.display
        host.controller.update(model: WorkspacesApplyPerFrameTests.model(6, titles: [2: "renamed while open"], version: 2),
                               actions: host.actions, animated: false, membershipKey: 0)
        for _ in 0..<10 { turn() }
        #expect(host.controller.swipe === swipe, "the row stays open")
        #expect(swipe.display !== shown, "the open row took the row's new layout")
        #expect(swipe.row.image !== before, "the open row's image was drawn again")
    }
}
#endif
