#if os(iOS)
import CmuxMetalList
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// VoiceOver reaches what the Metal list's host puts over the drawing, in list order: a SwiftUI item standing in a
/// row's room (a Mac line, the loading placeholder), a row's swipe actions, the inline rename field. The list's
/// elements were its drawn rows alone, so a hosted Mac line read as an empty button and a UI test found no swipe
/// action (WorkspacesMetalParityUITests, 2026-12-22).
@MainActor
@Suite(.serialized) struct WorkspacesMetalOverlayAccessibilityTests {
    private func turn() { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }

    private func model() -> WorkspacesListModel {
        var model = WorkspacesApplyPerFrameTests.model(4, version: 1)
        model.items["loading.m1"] = .loading
        model.sections[0].items.insert("loading.m1", at: 2)
        return model
    }

    @Test func hostedItemsAndOverlaysAreReachableInListOrder() throws {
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
            content: { _, _ in AnyView(Text("Loading the Mac").frame(height: 44)) },
            menu: { _, _ in nil },
            swipe: { _, _ in nil },
            refresh: nil
        )
        controller.update(model: model(), actions: actions, animated: false, membershipKey: 0)
        view.layoutIfNeeded()
        for _ in 0..<5 { turn() }
        let list = try #require(controller.list)
        let hostedView = try #require(list.scrollView.subviews.first { NSStringFromClass(type(of: $0)).contains("Hosting") })

        var elements = try #require(list.accessibilityElements)
        func position(_ match: (Any) -> Bool) -> Int? { elements.firstIndex(where: match) }
        func row(_ index: Int) -> Int? {
            position { ($0 as? UIAccessibilityElement)?.accessibilityLabel?.hasPrefix("agent \(index),") == true }
        }
        // The hosted item between rows 1 and 2, where it stands; no empty element for the room under it.
        let hostedAt = try #require(position { ($0 as? UIView) === hostedView })
        let (row1, row2) = (try #require(row(1)), try #require(row(2)))
        #expect(row1 < hostedAt && hostedAt < row2, "order: \(elements)")
        #expect(!elements.contains { element in
            // Room under a hosted view is in the list (a row) but no element VoiceOver lands on.
            guard let element = element as? UIAccessibilityElement, element.isAccessibilityElement else { return false }
            return (element.accessibilityLabel ?? "").isEmpty && (element.accessibilityIdentifier ?? "").isEmpty
        }, "an element with no label and no identifier")

        // A row's swipe actions (in the scroll view, over the row) come after the row; the rename field (on the list)
        // is reached too; a view hidden from VoiceOver and the scroll indicators are not.
        let rowFrame = try #require((elements[row2] as? UIAccessibilityElement)?.accessibilityFrameInContainerSpace)
        let close = UIButton(frame: CGRect(x: 300, y: rowFrame.minY + list.scrollView.contentOffset.y, width: 80,
                                           height: rowFrame.height))
        close.accessibilityLabel = "Close"
        list.scrollView.addSubview(close)
        let rename = UITextField(frame: CGRect(x: 20, y: rowFrame.minY, width: 200, height: 30))
        list.addSubview(rename)
        let quiet = UIView(frame: rowFrame)
        quiet.accessibilityElementsHidden = true
        list.scrollView.addSubview(quiet)
        list.scrollView.flashScrollIndicators()
        elements = try #require(list.accessibilityElements)
        let closeAt = try #require(position { ($0 as? UIView) === close })
        let row2Now = try #require(row(2))
        #expect(closeAt > row2Now)
        if let row3 = row(3) { #expect(closeAt < row3) }
        #expect(position { ($0 as? UIView) === rename } != nil)
        #expect(position { ($0 as? UIView) === quiet } == nil)
        #expect(!elements.contains { NSStringFromClass(type(of: $0 as AnyObject)).contains("ScrollIndicator") })
    }
}
#endif
