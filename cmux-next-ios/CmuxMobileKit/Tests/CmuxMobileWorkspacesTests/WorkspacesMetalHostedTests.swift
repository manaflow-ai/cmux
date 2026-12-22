#if os(iOS)
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// The SwiftUI items over the Metal list (Mac lines, the asleep note, placeholders) are measured when they change or
/// the list's width does, as the UIKit list reconfigures only changed cells. Every whole update measured each one
/// again, and the first ones were measured a model late, in a frame of their own (the list bench's open, 2026-12-22).
@MainActor
@Suite(.serialized) struct WorkspacesMetalHostedTests {
    private func model(version: Int, loading: Bool = true) -> WorkspacesListModel {
        var model = WorkspacesApplyPerFrameTests.model(20, version: version)
        if loading {
            model.items["loading.m1"] = .loading
            model.sections[0].items.append("loading.m1")
        }
        return model
    }

    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    @Test func aHostedItemIsMeasuredWhenItOrTheWidthChanges() throws {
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
            content: { _, _ in AnyView(Text("Loading").frame(height: 44)) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: model(version: 1), actions: actions, animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        turn()
        let first = controller.hostedMeasures
        #expect(first >= 1)
        // A whole new model with the same hosted item: not measured again.
        controller.update(model: model(version: 2), actions: actions, animated: false, membershipKey: 0)
        turn()
        #expect(controller.hostedMeasures == first)
        // A new width: measured again, in the layout pass.
        window.frame.size.width = 375
        window.layoutIfNeeded()
        view.layoutIfNeeded()
        #expect(controller.hostedMeasures == first + 1)
    }

    /// A Dynamic Type change measures the hosted items again at the new size: a Mac line kept its old height, so the
    /// rows under it sat where the old size put them (the verifier's pass 1, 2026-12-22).
    @Test func aTextSizeChangeMeasuresTheHostedItemsAgain() throws {
        let controller = WorkspacesMetalController(control: WorkspacesListControl())
        let view = controller.makeView()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        let screen = UIViewController()
        window.rootViewController = screen
        view.frame = screen.view.bounds
        view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        screen.view.addSubview(view)
        window.traitOverrides.preferredContentSizeCategory = .large
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        let store = AppStore.mock()
        let creator = WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero))
        let owner = WorkspacesList(store: store, creator: creator, open: { _ in })
        let actions = WorkspacesCollectionActions(
            row: { model in WorkspaceListRow(model: model, host: owner).equatable() },
            content: { _, _ in AnyView(Text("MacBook Pro · Last seen 2h ago").font(.subheadline)) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: model(version: 1), actions: actions, animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        turn()
        let before = try #require(controller.snapshots.hostedHeights["loading.m1"])
        let measured = controller.hostedMeasures
        window.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        window.layoutIfNeeded()
        view.layoutIfNeeded()
        turn()
        #expect(controller.hostedMeasures > measured, "measured again at the new size")
        let after = try #require(controller.snapshots.hostedHeights["loading.m1"])
        #expect(after > before, "taller at AX-XL: \(before) -> \(after)")
        #expect(controller.hostedTextSize == .accessibilityExtraLarge)
    }
}
#endif
